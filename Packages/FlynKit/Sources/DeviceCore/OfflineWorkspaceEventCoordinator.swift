import CoreGraphics
import Foundation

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
        case selectDevice(UUID?, WorkspaceWindowID, InteractionScopeToken)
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
    /// 1. 先同步失效旧呈现凭据、仅撤销该设备旧授权、注册新 `SurfaceBindingKey` 到 `DeviceSession.permitBox`；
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

    public func dispatchSelectDevice(_ deviceID: UUID?, in windowID: WorkspaceWindowID) {
        let scope = controller.captureScopeToken(windowID: windowID, deviceID: deviceID)
        enqueue(.selectDevice(deviceID, windowID, scope))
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
                // P0-R2-1：核对入队作用域令牌；若入队后发生失焦/切窗/总览/单机/缩放/弹层/本设备故障重绑，静默丢弃！
                guard controller.isScopeTokenValid(scope),
                      controller.isApplicationActive,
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

            case .selectDevice(let deviceID, let windowID, let scope):
                guard controller.isScopeTokenValid(scope) else {
                    continue
                }
                await controller.selectDeviceExplicitly(deviceID, in: windowID)
                onStateDidChange?()

            case .shortcut(let action, let focus, let sourceWindow, let scope, let requireActiveSourceWindow, let completion):
                // ① / P0-R2-1：消费时强核对入队作用域令牌与真实来源窗（跨越 主→副→主 或 失焦→重聚焦 均丢弃，绝不转交他窗）。
                guard controller.isScopeTokenValid(scope),
                      controller.isApplicationActive,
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
