import CoreGraphics
import Foundation

/// 生产级内存截图弹窗不可变回调句柄（R4-B）：
/// 每次截图预览（由 `windowID` + 不可变 `presentationID` 唯一标识）创建独立句柄；
/// `onBindingSetNil`、`onDismiss`、`onCloseButton` 均在生成时不可变捕获该次呈现的 `(windowID, presentationID)`，
/// 绝不读取可变共享 `@State`，也绝不回落读取窗口当前最新截图 ID。
public struct ScreenshotSheetBindingCallbacks {
    public let windowID: WorkspaceWindowID
    public let presentationID: UUID
    public let onBindingSetNil: @MainActor () -> Bool
    public let onDismiss: @MainActor () -> Bool
    public let onCloseButton: @MainActor () -> Bool

    public init(
        windowID: WorkspaceWindowID,
        presentationID: UUID,
        onBindingSetNil: @escaping @MainActor () -> Bool,
        onDismiss: @escaping @MainActor () -> Bool,
        onCloseButton: @escaping @MainActor () -> Bool
    ) {
        self.windowID = windowID
        self.presentationID = presentationID
        self.onBindingSetNil = onBindingSetNil
        self.onDismiss = onDismiss
        self.onCloseButton = onCloseButton
    }
}

/// App 与无头回归共用的生产级主线程事件协调器（P0-2 / P0-3 / P1-3 / P0-R2-1 / P1-R2-3）。
///
/// 关键保证：
/// 1. 严格 FIFO 串行消费：指针按下/拖动/抬起、快捷键、窗口切换、呈现回执、旋转与断连/恢复均按到达顺序串行执行；
/// 2. 精准作用域失效（P0-R2-1）：每个指针与快捷键在入队时刻捕获 `(globalEpoch, windowID, windowEpoch, deviceID, deviceEpoch)`
///    三层作用域令牌；当发生应用失焦、切副窗、总览、单机、缩放、打开弹层或单设备故障/旋转时，同步推进对应作用域 epoch，
///    消费时精准作废失效的旧事件，绝不无差别清空其他窗口或未受影响设备的合法队列；
/// 3. 真实来源窗归属（①）：快捷键强制校验来源窗仍是当前 `activeWindowID` 且作用域未过期，绝不以新活动窗替代原来源，
///    跨 `主→副→主` 或 `失焦→重聚焦` 的旧事件必被丢弃；
/// 4. 生产与测试同路：`App/Flyn` 与无头回归测试直接驱动同一生产协调器。
@MainActor
public final class OfflineWorkspaceEventCoordinator {
    public struct PointerPayload: Sendable {
        public let windowID: WorkspaceWindowID
        public let surfaceID: UUID
        public let deviceID: UUID
        public let viewPoint: CGPoint
        public let viewport: SurfaceViewport
        public let clickCount: Int
        public let owner: InputOwner

        public init(
            windowID: WorkspaceWindowID,
            surfaceID: UUID,
            deviceID: UUID,
            viewPoint: CGPoint,
            viewport: SurfaceViewport,
            clickCount: Int = 1,
            owner: InputOwner = .localUser
        ) {
            self.windowID = windowID
            self.surfaceID = surfaceID
            self.deviceID = deviceID
            self.viewPoint = viewPoint
            self.viewport = viewport
            self.clickCount = clickCount
            self.owner = owner
        }
    }

    private enum QueuedEvent {
        case pointerDown(PointerPayload, InteractionScopeToken, (@MainActor (PointerEventOutcome) -> Void)?)
        case pointerDragged(PointerPayload, InteractionScopeToken, (@MainActor (PointerEventOutcome) -> Void)?)
        case pointerUp(PointerPayload, InteractionScopeToken, (@MainActor (PointerEventOutcome) -> Void)?)
        case windowActivated(WorkspaceWindowID)
        case applicationActiveChanged(Bool)
        case surfaceActorReconcile(SurfaceBindingKey)
        case presentationReceipt(PresentationReceipt, (@MainActor (Bool) -> Void)?)
        case layoutMode(WorkspaceLayoutMode, WorkspaceWindowID)
        case toggleSolo(WorkspaceWindowID, UUID?)
        case workspaceLayoutMode(WorkspaceLayoutMode)
        case toggleFocusMode(UUID?)
        case escapeRestoreWorkspace
        case closeDeviceWindow(UUID)
        case reopenDeviceWindow(UUID, isColdStart: Bool)
        case restoreAllDeviceWindows
        case selectDevice(UUID?, WorkspaceWindowID, WorkspaceWindowID, InteractionScopeToken)
        case shortcut(WorkspaceShortcutAction, ShortcutFocusState, WorkspaceWindowID, InteractionScopeToken, Bool, (@MainActor (ShortcutDispatchOutcome) -> Void)?)
        case closeSecondaryWindow
        case reopenSecondaryWindow(isColdStart: Bool)
        case simulateDisconnect(UUID, (@MainActor () -> Void)?)
        case simulateRecover(UUID, (@MainActor (FrameSnapshot?) -> Void)?)
        case rotateDevice(UUID, (@MainActor (FrameSnapshot?) -> Void)?)
        case barrierFlush(CheckedContinuation<Void, Never>)
    }

    public let controller: OfflineWorkspaceController
    public var onStateDidChange: (@MainActor () -> Void)?

    private var queue: [QueuedEvent] = []
    private var isDraining: Bool = false
    private var drainTask: Task<Void, Never>?

    public init(controller: OfflineWorkspaceController) {
        self.controller = controller
    }

    // MARK: - P0-3 画布初始化与重绑严格同步衔接

    /// 供 `DeviceMetalSurfaceView` 初始化与 `rebindIfNeeded` 共用的生产绑定衔接：
    /// 1. 先同步失效旧呈现凭据、仅撤销该设备旧授权、注册新 `SurfaceBindingKey` 到 `DeviceSession.permitStateMachine`；
    /// 2. 再执行 `onRendererRebind(key)`（绑定/重绑 `MetalVideoRenderer` 并开启 `MTKView`）；
    /// 3. 最后将 actor 对齐排入 FIFO 队列。
    @discardableResult
    public func bindSurfaceSynchronously(
        windowID: WorkspaceWindowID,
        surfaceID: UUID,
        bindingGeneration: UInt64,
        deviceID: UUID,
        onRendererRebind: (SurfaceBindingKey) -> Void
    ) -> SurfaceBindingKey {
        let key = controller.bindSurfaceSynchronously(
            windowID: windowID,
            surfaceID: surfaceID,
            bindingGeneration: bindingGeneration,
            deviceID: deviceID
        )
        onRendererRebind(key)
        onStateDidChange?()
        enqueue(.surfaceActorReconcile(key))
        return key
    }

    // MARK: - 指针事件 FIFO 调度（入队绑定三层作用域令牌 · P0-1 / P0-2 / P0-R2-1）

    public func dispatchPointerDown(
        _ payload: PointerPayload,
        completion: (@MainActor (PointerEventOutcome) -> Void)? = nil
    ) {
        let scope = controller.captureScopeToken(windowID: payload.windowID, deviceID: payload.deviceID)
        enqueue(.pointerDown(payload, scope, completion))
    }

    public func dispatchPointerDragged(
        _ payload: PointerPayload,
        completion: (@MainActor (PointerEventOutcome) -> Void)? = nil
    ) {
        let scope = controller.captureScopeToken(windowID: payload.windowID, deviceID: payload.deviceID)
        enqueue(.pointerDragged(payload, scope, completion))
    }

    public func dispatchPointerUp(
        _ payload: PointerPayload,
        completion: (@MainActor (PointerEventOutcome) -> Void)? = nil
    ) {
        let scope = controller.captureScopeToken(windowID: payload.windowID, deviceID: payload.deviceID)
        enqueue(.pointerUp(payload, scope, completion))
    }

    // MARK: - 窗口激活、失焦、弹层与缩放（同步状态更新 + 精准作用域失效）

    public func dispatchWindowActivated(_ windowID: WorkspaceWindowID) {
        // ① / P0-R2-1：同步更新 activeWindowID 并推进 globalInteractionEpoch、切副窗同步撤权。
        controller.setActiveWindowSynchronously(windowID)
        onStateDidChange?()
        enqueue(.windowActivated(windowID))
    }

    public func dispatchApplicationActiveChanged(_ active: Bool) {
        // ① / P0-R2-1：同步更新 isApplicationActive 并推进 globalInteractionEpoch、失焦同步撤权。
        controller.setApplicationActiveSynchronously(active)
        onStateDidChange?()
        enqueue(.applicationActiveChanged(active))
    }

    public func dispatchModalPresentationChanged(_ modal: ActiveModalPresentation?) {
        controller.setModalPresentation(modal)
        onStateDidChange?()
    }

    public func dispatchDismissModal(in windowID: WorkspaceWindowID) {
        controller.dismissModal(in: windowID)
        onStateDidChange?()
    }

    /// R3 ②：按窗口 + 唯一呈现标识发起异步内存截图请求。
    public func dispatchBeginScreenshotCapture(
        of deviceID: UUID,
        in windowID: WorkspaceWindowID,
        presentationID: UUID = UUID()
    ) -> PendingScreenshotToken? {
        let token = controller.beginScreenshotCapture(of: deviceID, in: windowID, presentationID: presentationID)
        onStateDidChange?()
        return token
    }

    /// R3 ②：完成并呈现内存截图（自动过滤窗口关闭/重开/被新预览替换后的迟到交付）。
    @discardableResult
    public func dispatchCompleteScreenshotCapture(
        _ token: PendingScreenshotToken,
        snapshot: FrameSnapshot
    ) -> ScreenshotPreviewPresentation? {
        let presentation = controller.completeScreenshotCapture(token, snapshot: snapshot)
        onStateDidChange?()
        return presentation
    }

    /// R3 ②：同步呈现内存截图预览。
    @discardableResult
    public func dispatchPresentScreenshot(
        of deviceID: UUID,
        snapshot: FrameSnapshot,
        in windowID: WorkspaceWindowID,
        presentationID: UUID = UUID()
    ) -> ScreenshotPreviewPresentation? {
        let presentation = controller.presentScreenshot(of: deviceID, snapshot: snapshot, in: windowID, presentationID: presentationID)
        onStateDidChange?()
        return presentation
    }

    /// R3 ②：严格按 `(windowID, presentationID)` 关闭内存截图预览，迟到或重复关闭幂等忽略。
    @discardableResult
    public func dispatchDismissScreenshot(
        in windowID: WorkspaceWindowID,
        presentationID: UUID
    ) -> Bool {
        let dismissed = controller.dismissScreenshot(in: windowID, presentationID: presentationID)
        onStateDidChange?()
        return dismissed
    }

    /// R4-B：为指定窗口的某次截图呈现生成不可变回调句柄（`WorkspaceView` / `WorkspaceViewModel` 与无头回归共用同一生产路径）。
    public func makeScreenshotSheetCallbacks(
        for windowID: WorkspaceWindowID,
        presentationID: UUID
    ) -> ScreenshotSheetBindingCallbacks {
        let dismissForThisPresentation: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.dispatchDismissScreenshot(in: windowID, presentationID: presentationID)
        }
        return ScreenshotSheetBindingCallbacks(
            windowID: windowID,
            presentationID: presentationID,
            onBindingSetNil: dismissForThisPresentation,
            onDismiss: dismissForThisPresentation,
            onCloseButton: dismissForThisPresentation
        )
    }

    public func dispatchPresentOfflineBoundaryInfo(in windowID: WorkspaceWindowID) {
        controller.presentOfflineBoundaryInfo(in: windowID)
        onStateDidChange?()
    }

    public func dispatchDismissOfflineBoundaryInfo(in windowID: WorkspaceWindowID) {
        controller.dismissOfflineBoundaryInfo(in: windowID)
        onStateDidChange?()
    }

    /// R3 ③：应用级系统模态（与普通窗口 Sheet 严格分离），进入即同步全局撤权、退出绝不自动重授权。
    public func dispatchApplicationModalChanged(_ presented: Bool) {
        controller.setApplicationModalPresentedSynchronously(presented)
        onStateDidChange?()
    }

    public func dispatchZoomAdjusted(delta: Double, in windowID: WorkspaceWindowID) {
        controller.adjustZoom(delta: delta, in: windowID)
        onStateDidChange?()
    }

    public func dispatchZoomReset(in windowID: WorkspaceWindowID) {
        controller.resetZoom(in: windowID)
        onStateDidChange?()
    }

    public func dispatchEscapeRestore(in windowID: WorkspaceWindowID) {
        controller.escapeRestore(in: windowID)
        onStateDidChange?()
    }

    public func dispatchLayoutMode(_ mode: WorkspaceLayoutMode, in windowID: WorkspaceWindowID) {
        controller.prepareLayoutModeSynchronously(mode, in: windowID)
        onStateDidChange?()
        enqueue(.layoutMode(mode, windowID))
    }

    public func dispatchToggleSolo(in windowID: WorkspaceWindowID, deviceID: UUID? = nil) {
        controller.prepareToggleSoloSynchronously(in: windowID)
        onStateDidChange?()
        enqueue(.toggleSolo(windowID, deviceID))
    }

    public func dispatchWorkspaceLayoutMode(_ mode: WorkspaceLayoutMode) {
        controller.prepareWorkspaceLayoutModeSynchronously(mode)
        onStateDidChange?()
        enqueue(.workspaceLayoutMode(mode))
    }

    public func dispatchToggleFocusMode(for deviceID: UUID? = nil) {
        controller.revokeGlobalInputTargetSynchronously(
            reason: "聚焦模式切换（同步抢占撤权）",
            endActiveGestureIfTrusted: true
        )
        onStateDidChange?()
        enqueue(.toggleFocusMode(deviceID))
    }

    public func dispatchEscapeRestoreWorkspace() {
        enqueue(.escapeRestoreWorkspace)
    }

    public func dispatchCloseDeviceWindow(_ deviceID: UUID) {
        enqueue(.closeDeviceWindow(deviceID))
    }

    public func dispatchReopenDeviceWindow(_ deviceID: UUID, isColdStart: Bool = false) {
        enqueue(.reopenDeviceWindow(deviceID, isColdStart: isColdStart))
    }

    public func dispatchRestoreAllDeviceWindows() {
        controller.prepareRestoreAllDeviceWindowsSynchronously()
        enqueue(.restoreAllDeviceWindows)
    }

    public func dispatchWindowMoveOrResize(
        deviceID: UUID,
        isResize: Bool,
        manualFrame: CGRect? = nil,
        newScale: Double? = nil
    ) {
        controller.notifyWindowMoveOrResize(
            deviceID: deviceID,
            isResize: isResize,
            manualFrame: manualFrame,
            newScale: newScale
        )
        onStateDidChange?()
    }

    public func dispatchToggleCaptionsVisible() {
        controller.toggleCaptionsVisible()
        onStateDidChange?()
    }

    public func dispatchToggleConsoleCollapsed() {
        controller.toggleConsoleCollapsed()
        onStateDidChange?()
    }

    public func dispatchSetPageCapacity(_ capacity: Int) {
        controller.setPageCapacity(capacity)
        onStateDidChange?()
    }

    /// 显式切换目标（R3 ①）：严格区分发起窗口 `sourceWindow` 与设备所属窗口 `deviceWindow`。
    /// 活动窗选择仅投屏/异窗目标或切离当前已授权目标时入队瞬间同步撤权并推进 `globalInteractionEpoch`；
    /// 非活动/失效来源窗发出的选择直接忽略，绝不污染当前活动目标。
    public func dispatchSelectDevice(
        _ deviceID: UUID?,
        in deviceWindow: WorkspaceWindowID,
        from sourceWindow: WorkspaceWindowID? = nil
    ) {
        let originWindow = sourceWindow ?? deviceWindow
        guard controller.prepareSelectDeviceSynchronously(deviceID, in: deviceWindow, from: originWindow) else {
            return
        }
        onStateDidChange?()
        let scope = controller.captureScopeToken(windowID: originWindow, deviceID: deviceID)
        enqueue(.selectDevice(deviceID, deviceWindow, originWindow, scope))
    }

    /// 快捷键入队（①）：绑定确认的真实来源窗 `sourceWindowID` 与入队时刻作用域令牌；
    /// 来源窗无法确认（传 `nil` 且调用方要求严格来源）或已非当前活动窗/作用域已过期时直接丢弃，绝不转给其他窗。
    public func dispatchShortcut(
        _ action: WorkspaceShortcutAction,
        focus: ShortcutFocusState = .canvas,
        in explicitWindowID: WorkspaceWindowID? = nil,
        requireActiveSourceWindow: Bool = true,
        completion: (@MainActor (ShortcutDispatchOutcome) -> Void)? = nil
    ) {
        let sourceWindow = explicitWindowID ?? controller.activeWindowID
        if requireActiveSourceWindow && sourceWindow != controller.activeWindowID {
            completion?(.ignoredForFocusedControl)
            return
        }
        let scope = controller.captureScopeToken(windowID: sourceWindow, deviceID: nil)
        enqueue(.shortcut(action, focus, sourceWindow, scope, requireActiveSourceWindow, completion))
    }

    public func dispatchPresentationReceipt(
        _ receipt: PresentationReceipt,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        enqueue(.presentationReceipt(receipt, completion))
    }

    public func dispatchCloseSecondaryWindow() {
        enqueue(.closeSecondaryWindow)
    }

    public func dispatchReopenSecondaryWindow(isColdStart: Bool = false) {
        enqueue(.reopenSecondaryWindow(isColdStart: isColdStart))
    }

    public func dispatchSimulateDisconnect(
        deviceID: UUID,
        completion: (@MainActor () -> Void)? = nil
    ) {
        enqueue(.simulateDisconnect(deviceID, completion))
    }

    public func dispatchSimulateRecover(
        deviceID: UUID,
        completion: (@MainActor (FrameSnapshot?) -> Void)? = nil
    ) {
        enqueue(.simulateRecover(deviceID, completion))
    }

    public func dispatchRotateDevice(
        deviceID: UUID,
        completion: (@MainActor (FrameSnapshot?) -> Void)? = nil
    ) {
        enqueue(.rotateDevice(deviceID, completion))
    }

    public func dispatchPrecisionHover(
        in windowID: WorkspaceWindowID,
        on deviceID: UUID,
        viewPoint: CGPoint?,
        viewport: SurfaceViewport
    ) {
        controller.updatePrecisionHover(in: windowID, on: deviceID, viewPoint: viewPoint, viewport: viewport)
        onStateDidChange?()
    }

    /// 等待当前已入队的全部 FIFO 事件按序处理完毕（确定性同步点，严禁 sleep）。
    public func drainPendingEvents() async {
        await withCheckedContinuation { continuation in
            enqueue(.barrierFlush(continuation))
        }
    }

    // MARK: - FIFO 串行泵

    private func enqueue(_ event: QueuedEvent) {
        queue.append(event)
        guard !isDraining else { return }
        isDraining = true
        drainTask = Task { @MainActor [weak self] in
            await self?.runDrainLoop()
        }
    }

    private func runDrainLoop() async {
        while !queue.isEmpty {
            let event = queue.removeFirst()
            switch event {
            case .pointerDown(let p, let scope, let completion):
                // P0-R2-1 / R3 ③：核对入队作用域令牌、应用焦点、应用级模态与单窗弹层，失效即刻静默丢弃。
                guard controller.isScopeTokenValid(scope),
                      controller.isApplicationActive,
                      !controller.isApplicationModalPresented,
                      !controller.isModalPresented(in: p.windowID) else {
                    completion?(.blockedNotReady(p.deviceID, reason: "事件入队后状态已抢占或撤权，已作废旧指针按下"))
                    continue
                }
                let outcome = await controller.pointerDown(
                    in: p.windowID,
                    surfaceID: p.surfaceID,
                    deviceID: p.deviceID,
                    viewPoint: p.viewPoint,
                    viewport: p.viewport,
                    clickCount: p.clickCount,
                    owner: p.owner
                )
                onStateDidChange?()
                completion?(outcome)

            case .pointerDragged(let p, let scope, let completion):
                guard controller.isScopeTokenValid(scope),
                      controller.isApplicationActive,
                      !controller.isApplicationModalPresented,
                      !controller.isModalPresented(in: p.windowID) else {
                    completion?(.noActivePress)
                    continue
                }
                let outcome = controller.pointerDragged(
                    in: p.windowID,
                    surfaceID: p.surfaceID,
                    deviceID: p.deviceID,
                    viewPoint: p.viewPoint,
                    viewport: p.viewport
                )
                onStateDidChange?()
                completion?(outcome)

            case .pointerUp(let p, let scope, let completion):
                guard controller.isScopeTokenValid(scope),
                      controller.isApplicationActive,
                      !controller.isApplicationModalPresented,
                      !controller.isModalPresented(in: p.windowID) else {
                    completion?(.noActivePress)
                    continue
                }
                let outcome = controller.pointerUp(
                    in: p.windowID,
                    surfaceID: p.surfaceID,
                    deviceID: p.deviceID,
                    viewPoint: p.viewPoint,
                    viewport: p.viewport
                )
                onStateDidChange?()
                completion?(outcome)

            case .windowActivated:
                // 同步入口已完成权威状态切换；此处仅做 UI 同步点，绝不用队列中的旧激活事件覆盖更新的窗口切换。
                onStateDidChange?()

            case .applicationActiveChanged:
                onStateDidChange?()

            case .surfaceActorReconcile(let key):
                if let dev = controller.device(withID: key.deviceID),
                   controller.currentSurfaceBinding(for: key.deviceID) == key {
                    await dev.session.bindSurface(key)
                    onStateDidChange?()
                }

            case .presentationReceipt(let receipt, let completion):
                let accepted = await controller.receivePresentationReceipt(receipt)
                onStateDidChange?()
                completion?(accepted)

            case .layoutMode(let mode, let windowID):
                await controller.setLayoutMode(mode, in: windowID)
                onStateDidChange?()

            case .toggleSolo(let windowID, let deviceID):
                await controller.toggleSolo(in: windowID, deviceID: deviceID)
                onStateDidChange?()

            case .workspaceLayoutMode(let mode):
                await controller.setWorkspaceLayoutMode(mode)
                onStateDidChange?()

            case .toggleFocusMode(let deviceID):
                await controller.toggleFocusMode(for: deviceID)
                onStateDidChange?()

            case .escapeRestoreWorkspace:
                await controller.escapeRestoreWorkspace()
                onStateDidChange?()

            case .closeDeviceWindow(let deviceID):
                await controller.closeDeviceWindow(deviceID)
                onStateDidChange?()

            case .reopenDeviceWindow(let deviceID, let isColdStart):
                await controller.reopenDeviceWindow(deviceID, isColdStart: isColdStart)
                onStateDidChange?()

            case .restoreAllDeviceWindows:
                await controller.restoreAllDeviceWindows()
                onStateDidChange?()

            case .selectDevice(let deviceID, let deviceWindow, let originWindow, let scope):
                guard controller.isScopeTokenValid(scope),
                      controller.isApplicationActive,
                      !controller.isApplicationModalPresented,
                      !controller.isModalPresented(in: originWindow),
                      controller.activeWindowID == originWindow else {
                    continue
                }
                await controller.selectDeviceExplicitly(
                    deviceID,
                    in: deviceWindow,
                    from: originWindow,
                    alreadyPreparedSynchronously: true
                )
                onStateDidChange?()

            case .shortcut(let action, let focus, let sourceWindow, let scope, let requireActiveSourceWindow, let completion):
                // ① / P0-R2-1 / R3 ③：消费时强核对入队作用域令牌、应用级模态、单窗弹层与真实来源窗（绝不转交他窗）。
                guard controller.isScopeTokenValid(scope),
                      controller.isApplicationActive,
                      !controller.isApplicationModalPresented,
                      !controller.isModalPresented(in: sourceWindow),
                      (!requireActiveSourceWindow || controller.activeWindowID == sourceWindow) else {
                    completion?(.ignoredForFocusedControl)
                    continue
                }
                let outcome = await controller.handleShortcut(action, focus: focus, in: sourceWindow)
                onStateDidChange?()
                completion?(outcome)

            case .closeSecondaryWindow:
                await controller.closeSecondaryWindow()
                onStateDidChange?()

            case .reopenSecondaryWindow(let isColdStart):
                await controller.reopenSecondaryWindow(isColdStart: isColdStart)
                onStateDidChange?()

            case .simulateDisconnect(let deviceID, let completion):
                await controller.simulateDisconnect(deviceID: deviceID)
                onStateDidChange?()
                completion?()

            case .simulateRecover(let deviceID, let completion):
                let frame = await controller.simulateRecover(deviceID: deviceID)
                onStateDidChange?()
                completion?(frame)

            case .rotateDevice(let deviceID, let completion):
                let frame = await controller.rotateDevice(deviceID)
                onStateDidChange?()
                completion?(frame)

            case .barrierFlush(let continuation):
                continuation.resume()
            }
        }
        isDraining = false
        drainTask = nil
    }
}
