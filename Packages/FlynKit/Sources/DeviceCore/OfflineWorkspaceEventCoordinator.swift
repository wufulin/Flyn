import CoreGraphics
import Foundation

/// App 与无头回归共用的生产级主线程事件协调器（P0-2 / P0-3 / P1-3）。
///
/// 关键保证：
/// 1. 严格 FIFO 串行消费：指针按下/拖动/抬起、快捷键、窗口切换、呈现回执均按到达顺序串行执行，
///    消除 `WorkspaceViewModel` 非结构化 `Task` 导致 `pointerUp` 抢跑 `pointerDown` 的漏击与 `activePress` 悬挂；
/// 2. 同步抢占撤权快路径：应用失焦、切副窗、打开弹层、缩放变更、画布初始化/重绑在同步入口立即推进
///    `interactionEpoch` 并撤权/失效旧凭据，挂起中的异步按下恢复后绝不复活过期授权；
/// 3. 生产与测试同路：`App/Flyn`（`WorkspaceViewModel` + `DeviceMetalSurfaceView`）与无头回归测试
///    直接驱动同一生产协调器，绝不用测试专用替身绕开 App 事件衔接逻辑。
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
        case pointerDown(PointerPayload, (@MainActor (PointerEventOutcome) -> Void)?)
        case pointerDragged(PointerPayload, (@MainActor (PointerEventOutcome) -> Void)?)
        case pointerUp(PointerPayload, (@MainActor (PointerEventOutcome) -> Void)?)
        case windowActivated(WorkspaceWindowID)
        case applicationActiveChanged(Bool)
        case surfaceActorReconcile(SurfaceBindingKey)
        case presentationReceipt(PresentationReceipt, (@MainActor (Bool) -> Void)?)
        case layoutMode(WorkspaceLayoutMode, WorkspaceWindowID)
        case toggleSolo(WorkspaceWindowID, UUID?)
        case selectDevice(UUID?, WorkspaceWindowID)
        case shortcut(WorkspaceShortcutAction, ShortcutFocusState, WorkspaceWindowID?, (@MainActor (ShortcutDispatchOutcome) -> Void)?)
        case closeSecondaryWindow
        case reopenSecondaryWindow(isColdStart: Bool)
        case simulateDisconnect(UUID)
        case simulateRecover(UUID)
        case rotateDevice(UUID)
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
    /// 1. 先同步撤销旧授权、清空旧呈现凭据、注册新 `SurfaceBindingKey` 到 `DeviceSession.permitBox`；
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

    // MARK: - 指针事件 FIFO 调度（P0-1 / P0-2）

    public func dispatchPointerDown(
        _ payload: PointerPayload,
        completion: (@MainActor (PointerEventOutcome) -> Void)? = nil
    ) {
        enqueue(.pointerDown(payload, completion))
    }

    public func dispatchPointerDragged(
        _ payload: PointerPayload,
        completion: (@MainActor (PointerEventOutcome) -> Void)? = nil
    ) {
        enqueue(.pointerDragged(payload, completion))
    }

    public func dispatchPointerUp(
        _ payload: PointerPayload,
        completion: (@MainActor (PointerEventOutcome) -> Void)? = nil
    ) {
        enqueue(.pointerUp(payload, completion))
    }

    // MARK: - 窗口激活、失焦、弹层与缩放（同步抢占撤权 + FIFO 有序落地）

    public func dispatchWindowActivated(_ windowID: WorkspaceWindowID) {
        if windowID == .secondary {
            controller.revokeGlobalInputTargetSynchronously(
                reason: "切至副窗口（同步快路径撤权）",
                endActiveGestureIfTrusted: true
            )
            onStateDidChange?()
        }
        enqueue(.windowActivated(windowID))
    }

    public func dispatchApplicationActiveChanged(_ active: Bool) {
        if !active {
            controller.revokeGlobalInputTargetSynchronously(
                reason: "应用失焦（同步快路径撤权）",
                endActiveGestureIfTrusted: true
            )
            onStateDidChange?()
        }
        enqueue(.applicationActiveChanged(active))
    }

    public func dispatchModalPresentationChanged(_ modal: ActiveModalPresentation?) {
        controller.setModalPresentation(modal)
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
        if mode == .overview {
            controller.revokeGlobalInputTargetSynchronously(
                reason: "进入总览模式（同步快路径撤权）",
                endActiveGestureIfTrusted: true
            )
            onStateDidChange?()
        }
        enqueue(.layoutMode(mode, windowID))
    }

    public func dispatchToggleSolo(in windowID: WorkspaceWindowID, deviceID: UUID? = nil) {
        controller.revokeGlobalInputTargetSynchronously(
            reason: "单机放大切换（同步快路径撤权）",
            endActiveGestureIfTrusted: true
        )
        onStateDidChange?()
        enqueue(.toggleSolo(windowID, deviceID))
    }

    public func dispatchSelectDevice(_ deviceID: UUID?, in windowID: WorkspaceWindowID) {
        enqueue(.selectDevice(deviceID, windowID))
    }

    public func dispatchShortcut(
        _ action: WorkspaceShortcutAction,
        focus: ShortcutFocusState = .canvas,
        in windowID: WorkspaceWindowID? = nil,
        completion: (@MainActor (ShortcutDispatchOutcome) -> Void)? = nil
    ) {
        enqueue(.shortcut(action, focus, windowID, completion))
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

    public func dispatchSimulateDisconnect(deviceID: UUID) {
        enqueue(.simulateDisconnect(deviceID))
    }

    public func dispatchSimulateRecover(deviceID: UUID) {
        enqueue(.simulateRecover(deviceID))
    }

    public func dispatchRotateDevice(deviceID: UUID) {
        enqueue(.rotateDevice(deviceID))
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
            case .pointerDown(let p, let completion):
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

            case .pointerDragged(let p, let completion):
                let outcome = controller.pointerDragged(
                    in: p.windowID,
                    surfaceID: p.surfaceID,
                    deviceID: p.deviceID,
                    viewPoint: p.viewPoint,
                    viewport: p.viewport
                )
                onStateDidChange?()
                completion?(outcome)

            case .pointerUp(let p, let completion):
                let outcome = controller.pointerUp(
                    in: p.windowID,
                    surfaceID: p.surfaceID,
                    deviceID: p.deviceID,
                    viewPoint: p.viewPoint,
                    viewport: p.viewport
                )
                onStateDidChange?()
                completion?(outcome)

            case .windowActivated(let windowID):
                await controller.activateWindow(windowID)
                onStateDidChange?()

            case .applicationActiveChanged(let active):
                await controller.setApplicationActive(active)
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

            case .selectDevice(let deviceID, let windowID):
                await controller.selectDeviceExplicitly(deviceID, in: windowID)
                onStateDidChange?()

            case .shortcut(let action, let focus, let windowID, let completion):
                let outcome = await controller.handleShortcut(action, focus: focus, in: windowID)
                onStateDidChange?()
                completion?(outcome)

            case .closeSecondaryWindow:
                await controller.closeSecondaryWindow()
                onStateDidChange?()

            case .reopenSecondaryWindow(let isColdStart):
                await controller.reopenSecondaryWindow(isColdStart: isColdStart)
                onStateDidChange?()

            case .simulateDisconnect(let deviceID):
                await controller.simulateDisconnect(deviceID: deviceID)
                onStateDidChange?()

            case .simulateRecover(let deviceID):
                _ = await controller.simulateRecover(deviceID: deviceID)
                onStateDidChange?()

            case .rotateDevice(let deviceID):
                _ = await controller.rotateDevice(deviceID)
                onStateDidChange?()

            case .barrierFlush(let continuation):
                continuation.resume()
            }
        }
        isDraining = false
        drainTask = nil
    }
}
