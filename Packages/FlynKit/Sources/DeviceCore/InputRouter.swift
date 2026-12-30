import CoreGraphics
import Foundation
import os

/// 工作区布局模式。
public enum WorkspaceLayoutMode: String, Sendable, CaseIterable, Codable {
    case tile
    case focus
    case overview

    public var displayTitle: String {
        switch self {
        case .tile: return "平铺"
        case .focus: return "聚焦"
        case .overview: return "总览"
        }
    }
}

/// 指针点击来源与修饰键上下文，用于判定首击选中与已选即发策略（FLYN-004 / FLYN-005 / ADR 0009）。
public struct PointerClickContext: Sendable, Equatable {
    public let deviceID: UUID
    public let isSelected: Bool
    public let isSoloMode: Bool
    public let layoutMode: WorkspaceLayoutMode
    public let isViewOnly: Bool
    public let isControlReady: Bool
    public let clickCount: Int
    public let commandKeyPressed: Bool
    public let clickedCaptionLabel: Bool

    public init(
        deviceID: UUID,
        isSelected: Bool,
        isSoloMode: Bool,
        layoutMode: WorkspaceLayoutMode,
        isViewOnly: Bool,
        isControlReady: Bool,
        clickCount: Int,
        commandKeyPressed: Bool = false,
        clickedCaptionLabel: Bool = false
    ) {
        self.deviceID = deviceID
        self.isSelected = isSelected
        self.isSoloMode = isSoloMode
        self.layoutMode = layoutMode
        self.isViewOnly = isViewOnly
        self.isControlReady = isControlReady
        self.clickCount = clickCount
        self.commandKeyPressed = commandKeyPressed
        self.clickedCaptionLabel = clickedCaptionLabel
    }
}

/// FLYN-004 / FLYN-005 点击决策结果。
public enum PointerClickDecision: Sendable, Equatable {
    /// 仅选中/浏览目标设备，不向手机下发点击。
    case selectOnly(UUID)
    /// 立即向手机下发点击（无 315 ms 双击等待，连续快速点按不漏发）。
    case forwardTapImmediately(UUID)
    /// 放大进入单机模式（通过 Space 或显式按钮触发，不再依赖画面双击）。
    case enterSolo(UUID)
    /// 阻断下发，并向用户提示禁用原因（例如仅投屏或控制未就绪）。
    case blockAndExplain(UUID, reason: String)
}

/// 实现 FLYN-004 / FLYN-005（及 ADR 0009 修订）的点击决策器：
/// - 总览全程只导航，绝不下发控制；
/// - 未选中设备首击（含同一连击）只选中不下发；
/// - 已选中且可控设备点按立即下发，不以画面双击放大作为承诺，消除连续事件漏发；
/// - 放大/还原统一使用 Space 或明确按钮 + Esc。
public enum InputInteractionPolicy {
    public static func decide(_ context: PointerClickContext) -> PointerClickDecision {
        // 总览模式：全程只导航，绝不向设备发送操作。
        if context.layoutMode == .overview {
            return .selectOnly(context.deviceID)
        }

        // 画面外名称区：仅用于选中/导航，不向设备透传点击。
        if context.clickedCaptionLabel {
            return .selectOnly(context.deviceID)
        }

        // 仅投屏设备：始终阻断输入，绝不透传（也不以画面双击放大）。
        if context.isViewOnly {
            return .blockAndExplain(context.deviceID, reason: "仅投屏模式已阻断输入")
        }

        // 控制未就绪（例如离线冻结或等待有效呈现）：阻断下发。
        if !context.isControlReady {
            return .blockAndExplain(context.deviceID, reason: "控制通道未就绪，暂无法操作")
        }

        // 未选中的就绪可控设备：首击（含同一连击）只选中，绝不透传操作。
        if !context.isSelected {
            return .selectOnly(context.deviceID)
        }

        // 已选中且可控设备（含单机放大与平铺/聚焦）：点按与连续快速点击全部立即下发，无 315 ms 等待。
        return .forwardTapImmediately(context.deviceID)
    }
}

/// 多设备输入路由器：在操作产生瞬间钉死不可变 `InputContext`（含会话代次与连接纪元）、手势生命周期与坐标变换，严格防止跨机串控。
public final class InputRouter: @unchecked Sendable {
    private enum GestureFlightPhase: Equatable {
        case startingInFlight
        case active
        case endingInFlight
    }

    private struct PinnedGesture {
        let gestureID: UUID
        let context: InputContext
        var phase: GestureFlightPhase
    }

    private struct RouterState {
        var sessions: [UUID: DeviceSession] = [:]
        var selectedDeviceID: UUID?
        /// 每次切换目标、显式取消、注册或注销均严格递增，彻底封死 `beginGesture` 登记前窗口内的 ABA/取消/重注册竞态（P1-2）。
        var gestureEpoch: UInt64 = 0
        var nextSequence: UInt64 = 1
        var pinnedGesture: PinnedGesture?
        /// 记录在途 `beginGesture` 期间被切换目标/取消/注销时对应的可信取消标记，供 Phase 2 返回后精确回滚。
        var cancelledInFlightTrust: [UUID: Bool] = [:]
    }

    private let clock: any MonotonicClock
    private let stateLock: OSAllocatedUnfairLock<RouterState>

    public init(clock: any MonotonicClock = SystemMonotonicClock()) {
        self.clock = clock
        self.stateLock = OSAllocatedUnfairLock(initialState: RouterState())
    }

    public func register(session: DeviceSession) {
        let replacedGesture: (DeviceSession, UUID)? = stateLock.withLock { state in
            state.gestureEpoch &+= 1
            let previous = state.sessions[session.deviceID]
            state.sessions[session.deviceID] = session
            guard let previous, previous !== session else { return nil }
            if let pinned = state.pinnedGesture, pinned.context.deviceID == session.deviceID {
                if pinned.phase == .startingInFlight {
                    state.cancelledInFlightTrust[pinned.gestureID] = false
                }
                state.pinnedGesture = nil
                return (previous, pinned.gestureID)
            }
            return nil
        }
        // 同 deviceID 重注册新会话实例时，仅按本路由器原手势 ID 精确清理旧实例未闭合手势，不误伤其他路由器新发起的手势（R3 P1-2）。
        if let (previous, gestureID) = replacedGesture {
            previous.inputExecutor.cancelGestureIfMatchesAndDrain(
                gestureID: gestureID,
                endActiveGestureIfTrusted: false
            )
        }
    }

    public func unregister(deviceID: UUID) {
        let removedGesture: (DeviceSession, UUID)? = stateLock.withLock { state in
            state.gestureEpoch &+= 1
            if state.selectedDeviceID == deviceID {
                state.selectedDeviceID = nil
            }
            let removed = state.sessions.removeValue(forKey: deviceID)
            if let pinned = state.pinnedGesture, pinned.context.deviceID == deviceID {
                if pinned.phase == .startingInFlight {
                    state.cancelledInFlightTrust[pinned.gestureID] = false
                }
                state.pinnedGesture = nil
                if let removed {
                    return (removed, pinned.gestureID)
                }
            }
            return nil
        }
        if let (removedSession, gestureID) = removedGesture {
            removedSession.inputExecutor.cancelGestureIfMatchesAndDrain(
                gestureID: gestureID,
                endActiveGestureIfTrusted: false
            )
        }
    }

    public var selectedDeviceID: UUID? {
        stateLock.withLock { $0.selectedDeviceID }
    }

    /// 切换选中目标：若原设备有进行中或在途手势，先在原通道可信时按精确 `gestureID` 结束手势，绝不将后续抬起发给新设备或误伤其他路由器的活跃手势。
    public func selectDevice(_ deviceID: UUID?) {
        let gestureToEnd: (DeviceSession, UUID, UInt64)? = stateLock.withLock { state in
            let oldSelected = state.selectedDeviceID
            state.selectedDeviceID = deviceID
            if oldSelected != deviceID || deviceID == nil {
                state.gestureEpoch &+= 1
            }
            // R4 P1-1：即使原先 selectedDeviceID 已为 nil，只要存在目标设备与新选中不一致（含置 nil）的活跃或在途手势，也必须精确取消并撤销在途令牌。
            guard let pinned = state.pinnedGesture,
                  pinned.context.deviceID != deviceID,
                  let oldSession = state.sessions[pinned.context.deviceID] else {
                return nil
            }
            if pinned.phase == .startingInFlight {
                state.cancelledInFlightTrust[pinned.gestureID] = true
            }
            state.pinnedGesture = nil
            let seq = state.nextSequence
            state.nextSequence &+= 1
            return (oldSession, pinned.gestureID, seq)
        }

        if let (oldSession, gestureID, seq) = gestureToEnd {
            oldSession.inputExecutor.cancelGestureIfMatchesAndDrain(
                gestureID: gestureID,
                endActiveGestureIfTrusted: true,
                sequence: seq
            )
        }
    }

    /// 翻页、副屏断开、旋转、失焦或人工停止时调用：推进手势失效代次并按精确 `gestureID` 安全结束当前固定或在途手势。
    public func cancelActiveGesture(forDevice deviceID: UUID? = nil, channelTrusted: Bool = true) {
        let target: (DeviceSession, UUID, UInt64)? = stateLock.withLock { state in
            state.gestureEpoch &+= 1
            guard let pinned = state.pinnedGesture else { return nil }
            if let deviceID, pinned.context.deviceID != deviceID { return nil }
            if pinned.phase == .startingInFlight {
                state.cancelledInFlightTrust[pinned.gestureID] = channelTrusted
            }
            state.pinnedGesture = nil
            guard let session = state.sessions[pinned.context.deviceID] else { return nil }
            let seq = state.nextSequence
            state.nextSequence &+= 1
            return (session, pinned.gestureID, seq)
        }
        if let (session, gestureID, seq) = target {
            session.inputExecutor.cancelGestureIfMatchesAndDrain(
                gestureID: gestureID,
                endActiveGestureIfTrusted: channelTrusted,
                sequence: seq
            )
        }
    }

    /// 发送一次点按（将视口坐标通过 `CoordinateMapper` 校验并钉死不可变 `InputContext` 后送入目标设备一次性令牌提交流程）。
    @discardableResult
    public func sendTap(
        to deviceID: UUID,
        viewPoint: CGPoint,
        viewport: SurfaceViewport,
        owner: InputOwner = .localUser,
        expectedBinding: SurfaceBindingKey? = nil,
        authorizationSequence: UInt64? = nil,
        pinnedSession: SessionKey? = nil,
        pinnedGeometryID: UInt64? = nil,
        pinnedConnectionEpoch: UInt64? = nil
    ) -> InputDispatchResult {
        guard let session = sessionFor(deviceID) else {
            return .rejected(.transportDisconnected)
        }
        let permitSnap = session.currentPermitSnapshot
        guard let frame = permitSnap.latestFrame else {
            return session.inputExecutor.rejectUnmappedPointer()
        }

        switch CoordinateMapper.map(viewPoint: viewPoint, viewport: viewport, frame: frame) {
        case .failure(let reason):
            return .rejected(reason)
        case .success(let mapped):
            let context = InputContext(
                deviceID: deviceID,
                stateMachineInstanceID: permitSnap.stateMachineInstanceID,
                session: pinnedSession ?? permitSnap.session,
                connectionEpoch: pinnedConnectionEpoch ?? permitSnap.connectionEpoch,
                authorizationSequence: authorizationSequence ?? permitSnap.authorizationSequence,
                geometryID: pinnedGeometryID ?? frame.geometryID,
                owner: owner,
                binding: expectedBinding ?? permitSnap.activePresentation?.binding
            )
            let intent = InputIntent(
                intentID: UUID(),
                context: context,
                gestureID: nil,
                sequence: allocateSequence(),
                action: .tap(mapped.displayNormalized),
                enqueuedAtNanoseconds: clock.nowNanoseconds()
            )
            return session.inputExecutor.dispatchSynchronously(intent)
        }
    }

    /// 开始一次拖动手势，在按下时钉死不可变 `InputContext`（设备、会话代次、连接纪元、授权序号、几何、操作者与绑定）。
    @discardableResult
    public func beginGesture(
        on deviceID: UUID,
        viewPoint: CGPoint,
        viewport: SurfaceViewport,
        owner: InputOwner = .localUser,
        expectedBinding: SurfaceBindingKey? = nil,
        authorizationSequence: UInt64? = nil,
        pinnedSession: SessionKey? = nil,
        pinnedGeometryID: UInt64? = nil,
        pinnedConnectionEpoch: UInt64? = nil
    ) -> (gestureID: UUID?, result: InputDispatchResult) {
        // R5 P1-1：必须在等待许可状态机快照前即原子采样目标会话与 `entryGestureEpoch`；
        // 若在等待首次许可快照期间发生 `selectDevice(nil)` / `cancelActiveGesture` / `A→nil→A` / 重注册，立即中止绝不落盘。
        let (maybeSession, entryGestureEpoch): (DeviceSession?, UInt64) = stateLock.withLock { state in
            (state.sessions[deviceID], state.gestureEpoch)
        }
        guard let session = maybeSession else {
            return (nil, .rejected(.transportDisconnected))
        }
        // R4 P0-4：在清理前序手势之前即采样 `entryPermitSnap`，固定原会话/连接/授权/几何归属，防止清理期间迁移至新连接或新授权。
        let entryPermitSnap = session.currentPermitSnapshot

        // R3 P1-1 / R5 P1-1：先验证等待许可快照期间 `gestureEpoch` 与会话实例均未变化，再原子弹出上一条残留手势并锁定 `startGestureEpoch`；
        // 即使本次按下越界或无画面，也先安全清理前序活跃手势，绝不留下旧手势继续发送 MOVE。
        enum PreCleanupCheck {
            case ready(startGestureEpoch: UInt64, prior: (DeviceSession, UUID, UInt64)?)
            case rejected(InputRejectionReason)
        }
        let preCleanup: PreCleanupCheck = stateLock.withLock { state in
            guard state.sessions[deviceID] === session else {
                return .rejected(.transportDisconnected)
            }
            guard state.gestureEpoch == entryGestureEpoch else {
                return .rejected(.queueDrained)
            }
            var prior: (DeviceSession, UUID, UInt64)? = nil
            if let pinned = state.pinnedGesture {
                state.gestureEpoch &+= 1
                if pinned.phase == .startingInFlight {
                    state.cancelledInFlightTrust[pinned.gestureID] = true
                }
                state.pinnedGesture = nil
                if let prevSession = state.sessions[pinned.context.deviceID] {
                    let seq = state.nextSequence
                    state.nextSequence &+= 1
                    prior = (prevSession, pinned.gestureID, seq)
                }
            }
            return .ready(startGestureEpoch: state.gestureEpoch, prior: prior)
        }
        let startGestureEpoch: UInt64
        let priorToCancel: (DeviceSession, UUID, UInt64)?
        switch preCleanup {
        case .rejected(let reason):
            return (nil, .rejected(reason))
        case .ready(let epoch, let prior):
            startGestureEpoch = epoch
            priorToCancel = prior
        }
        if let (prevSession, prevGestureID, prevSeq) = priorToCancel {
            prevSession.inputExecutor.cancelGestureIfMatchesAndDrain(
                gestureID: prevGestureID,
                endActiveGestureIfTrusted: true,
                sequence: prevSeq
            )
        }

        guard let entryFrame = entryPermitSnap.latestFrame else {
            return (nil, session.inputExecutor.rejectUnmappedPointer())
        }
        let pinnedContext = InputContext(
            deviceID: deviceID,
            stateMachineInstanceID: entryPermitSnap.stateMachineInstanceID,
            session: pinnedSession ?? entryPermitSnap.session,
            connectionEpoch: pinnedConnectionEpoch ?? entryPermitSnap.connectionEpoch,
            authorizationSequence: authorizationSequence ?? entryPermitSnap.authorizationSequence,
            geometryID: pinnedGeometryID ?? entryFrame.geometryID,
            owner: owner,
            binding: expectedBinding ?? entryPermitSnap.activePresentation?.binding
        )
        let mappedDisplayPoint: NormalizedPoint
        switch CoordinateMapper.map(viewPoint: viewPoint, viewport: viewport, frame: entryFrame) {
        case .failure(let reason):
            return (nil, .rejected(reason))
        case .success(let ok):
            mappedDisplayPoint = ok.displayNormalized
        }

        if priorToCancel != nil {
            // 清理前序手势完成后严格复检入口快照归属：任一连接纪元、会话代次、授权序号或几何发生变化均立即中止（R4 P0-4）。
            let postCancelSnap = session.currentPermitSnapshot
            if postCancelSnap.stateMachineInstanceID != entryPermitSnap.stateMachineInstanceID
                || postCancelSnap.session != entryPermitSnap.session {
                return (nil, .rejected(.staleSession(expected: postCancelSnap.session.generation, actual: pinnedContext.session.generation)))
            }
            if postCancelSnap.connectionEpoch != entryPermitSnap.connectionEpoch {
                return (nil, .rejected(.staleConnectionEpoch(expected: postCancelSnap.connectionEpoch, actual: pinnedContext.connectionEpoch)))
            }
            if postCancelSnap.authorizationSequence != entryPermitSnap.authorizationSequence {
                return (nil, .rejected(.unauthorizedOrRevoked(expected: postCancelSnap.authorizationSequence, actual: pinnedContext.authorizationSequence)))
            }
            if postCancelSnap.geometryID != entryPermitSnap.geometryID {
                return (nil, .rejected(.geometryMismatch(expected: postCancelSnap.geometryID, actual: pinnedContext.geometryID)))
            }
        }

        let gestureID = UUID()
        let enqueuedAt = clock.nowNanoseconds()
        // 先在原子锁内严格校验目标会话仍为原实例且期间未发生任何切目标（含 A->nil->A）、取消、注销或重注册，再登记在途手势。
        enum PinAttempt {
            case pinned(sequence: UInt64, superseded: (DeviceSession, UUID, UInt64)?)
            case rejected(InputRejectionReason)
        }
        let pinAttempt: PinAttempt = stateLock.withLock { state in
            guard state.sessions[deviceID] === session else {
                return .rejected(.transportDisconnected)
            }
            guard state.gestureEpoch == startGestureEpoch else {
                return .rejected(.queueDrained)
            }
            var prevToCancel: (DeviceSession, UUID, UInt64)? = nil
            if let prev = state.pinnedGesture {
                if prev.phase == .startingInFlight {
                    state.cancelledInFlightTrust[prev.gestureID] = true
                }
                if let prevSession = state.sessions[prev.context.deviceID] {
                    let prevSeq = state.nextSequence
                    state.nextSequence &+= 1
                    prevToCancel = (prevSession, prev.gestureID, prevSeq)
                }
            }
            let seq = state.nextSequence
            state.nextSequence &+= 1
            state.pinnedGesture = PinnedGesture(
                gestureID: gestureID,
                context: pinnedContext,
                phase: .startingInFlight
            )
            return .pinned(sequence: seq, superseded: prevToCancel)
        }
        let intentSequence: UInt64
        switch pinAttempt {
        case .rejected(let reason):
            return (nil, .rejected(reason))
        case .pinned(let seq, let superseded):
            intentSequence = seq
            if let (prevSession, prevGestureID, prevSeq) = superseded {
                prevSession.inputExecutor.cancelGestureIfMatchesAndDrain(
                    gestureID: prevGestureID,
                    endActiveGestureIfTrusted: true,
                    sequence: prevSeq
                )
                // 取消并发前序手势后再次核对本次手势仍有效且归属未变。
                let stillPinned = stateLock.withLock { $0.pinnedGesture?.gestureID == gestureID }
                guard stillPinned else {
                    _ = stateLock.withLock { $0.cancelledInFlightTrust.removeValue(forKey: gestureID) }
                    return (nil, .rejected(.queueDrained))
                }
            }
        }
        let intent = InputIntent(
            intentID: UUID(),
            context: pinnedContext,
            gestureID: gestureID,
            sequence: intentSequence,
            action: .touchDown(mappedDisplayPoint),
            enqueuedAtNanoseconds: enqueuedAt
        )
        let result = session.inputExecutor.dispatchSynchronously(intent)
        if result.wasDispatched {
            let rollbackTrust: Bool? = stateLock.withLock { state in
                if var current = state.pinnedGesture, current.gestureID == gestureID {
                    current.phase = .active
                    state.pinnedGesture = current
                    state.cancelledInFlightTrust.removeValue(forKey: gestureID)
                    return nil
                }
                let trusted = state.cancelledInFlightTrust.removeValue(forKey: gestureID) ?? false
                let stillRegistered = state.sessions[deviceID] != nil
                return stillRegistered ? trusted : false
            }
            if let rollbackTrust {
                // 按下在途期间目标已切换或被取消：精确按 gestureID 回滚该刚落地的按下态，并在故障时同步广播快照。
                session.inputExecutor.cancelGestureIfMatchesAndDrain(
                    gestureID: gestureID,
                    endActiveGestureIfTrusted: rollbackTrust,
                    sequence: allocateSequence()
                )
                return (nil, .rejected(.queueDrained))
            }
            return (gestureID, result)
        }
        stateLock.withLock { state in
            if state.pinnedGesture?.gestureID == gestureID {
                state.pinnedGesture = nil
            }
            state.cancelledInFlightTrust.removeValue(forKey: gestureID)
        }
        return (nil, result)
    }

    /// 拖动移动：严格复用手势按下瞬间钉死的不可变 `InputContext`，绝不迁移至新会话、新连接或新选中设备。
    @discardableResult
    public func updateGesture(
        gestureID: UUID,
        viewPoint: CGPoint,
        viewport: SurfaceViewport
    ) -> InputDispatchResult {
        guard let pinned = pinnedGestureMatching(gestureID),
              let session = sessionFor(pinned.context.deviceID) else {
            return .rejected(.gestureMismatch)
        }
        let permitSnap = session.currentPermitSnapshot
        if permitSnap.session != pinned.context.session {
            _ = popPinnedGesture(matching: gestureID)
            session.inputExecutor.cancelGestureIfMatchesAndDrain(
                gestureID: pinned.gestureID,
                endActiveGestureIfTrusted: false,
                sequence: allocateSequence()
            )
            return .rejected(.staleSession(expected: permitSnap.session.generation, actual: pinned.context.session.generation))
        }
        guard let frame = permitSnap.latestFrame,
              frame.geometryID == pinned.context.geometryID else {
            _ = popPinnedGesture(matching: gestureID)
            session.inputExecutor.cancelGestureIfMatchesAndDrain(
                gestureID: pinned.gestureID,
                endActiveGestureIfTrusted: false,
                sequence: allocateSequence()
            )
            return .rejected(.geometryMismatch(expected: permitSnap.latestFrame?.geometryID ?? 0, actual: pinned.context.geometryID))
        }

        switch CoordinateMapper.map(viewPoint: viewPoint, viewport: viewport, frame: frame) {
        case .failure(let reason):
            return .rejected(reason)
        case .success(let mapped):
            let intent = InputIntent(
                intentID: UUID(),
                context: pinned.context,
                gestureID: pinned.gestureID,
                sequence: allocateSequence(),
                action: .touchMove(mapped.displayNormalized),
                enqueuedAtNanoseconds: clock.nowNanoseconds()
            )
            let result = session.inputExecutor.dispatchSynchronously(intent)
            if case .rejected(let reason) = result {
                switch reason {
                case .staleSession, .staleConnectionEpoch, .gestureMismatch, .transportDisconnected:
                    _ = popPinnedGesture(matching: gestureID)
                default:
                    break
                }
            }
            return result
        }
    }

    /// 结束拖动手势。
    @discardableResult
    public func endGesture(
        gestureID: UUID,
        viewPoint: CGPoint,
        viewport: SurfaceViewport
    ) -> InputDispatchResult {
        // R4 P1-1：将手势先置为 `.endingInFlight` 而非提前弹出，确保在途 `touchUp` 提交前若发生 `selectDevice(nil)` /
        // `cancelActiveGesture` / `unregister`，能够立即精确取消原手势并吊销在途 `touchUp` 令牌。
        guard let pinned = beginEndingPinnedGesture(matching: gestureID),
              let session = sessionFor(pinned.context.deviceID) else {
            return .rejected(.gestureMismatch)
        }
        defer {
            _ = popPinnedGesture(matching: gestureID)
        }
        let permitSnap = session.currentPermitSnapshot
        if permitSnap.session != pinned.context.session {
            // 仅按原 gestureID 精确清理，严禁误伤其他路由在同会话发起的新活跃手势或关闭健康连接（P1-3）。
            session.inputExecutor.cancelGestureIfMatchesAndDrain(
                gestureID: pinned.gestureID,
                endActiveGestureIfTrusted: false,
                sequence: allocateSequence()
            )
            return .rejected(.staleSession(expected: permitSnap.session.generation, actual: pinned.context.session.generation))
        }
        guard let frame = permitSnap.latestFrame,
              frame.geometryID == pinned.context.geometryID else {
            session.inputExecutor.cancelGestureIfMatchesAndDrain(
                gestureID: pinned.gestureID,
                endActiveGestureIfTrusted: false,
                sequence: allocateSequence()
            )
            return .rejected(.geometryMismatch(expected: permitSnap.latestFrame?.geometryID ?? 0, actual: pinned.context.geometryID))
        }

        let action: InputAction
        if case .success(let mapped) = CoordinateMapper.map(viewPoint: viewPoint, viewport: viewport, frame: frame) {
            action = .touchUp(mapped.displayNormalized)
        } else {
            action = .touchCancel
        }

        let intent = InputIntent(
            intentID: UUID(),
            context: pinned.context,
            gestureID: pinned.gestureID,
            sequence: allocateSequence(),
            action: action,
            enqueuedAtNanoseconds: clock.nowNanoseconds()
        )
        let result = session.inputExecutor.dispatchSynchronously(intent)
        if !result.wasDispatched {
            // 结束手势失败（如每纪元配额耗尽、撤权或写入失败）绝不留下远端悬空按下态：
            // 精确核对原 gestureID 经权威内核可信取消，否则关闭受污染连接并广播最新故障快照（P1-3 / R3 P2-1）。
            session.inputExecutor.cancelGestureIfMatchesAndDrain(
                gestureID: pinned.gestureID,
                endActiveGestureIfTrusted: true,
                sequence: allocateSequence()
            )
        }
        return result
    }

    /// 发送非坐标控制动作（如 Home、按键、已脱敏文本提交）。
    @discardableResult
    public func sendAction(
        _ action: InputAction,
        to deviceID: UUID,
        owner: InputOwner = .localUser,
        expectedBinding: SurfaceBindingKey? = nil,
        authorizationSequence: UInt64? = nil,
        pinnedConnectionEpoch: UInt64? = nil
    ) -> InputDispatchResult {
        guard let session = sessionFor(deviceID) else {
            return .rejected(.transportDisconnected)
        }
        let permitSnap = session.currentPermitSnapshot
        let context = InputContext(
            deviceID: deviceID,
            stateMachineInstanceID: permitSnap.stateMachineInstanceID,
            session: permitSnap.session,
            connectionEpoch: pinnedConnectionEpoch ?? permitSnap.connectionEpoch,
            authorizationSequence: authorizationSequence ?? permitSnap.authorizationSequence,
            geometryID: permitSnap.latestFrame?.geometryID ?? 0,
            owner: owner,
            binding: expectedBinding ?? permitSnap.activePresentation?.binding
        )
        let intent = InputIntent(
            intentID: UUID(),
            context: context,
            gestureID: nil,
            sequence: allocateSequence(),
            action: action,
            enqueuedAtNanoseconds: clock.nowNanoseconds()
        )
        return session.inputExecutor.dispatchSynchronously(intent)
    }

    private func sessionFor(_ deviceID: UUID) -> DeviceSession? {
        stateLock.withLock { $0.sessions[deviceID] }
    }

    private func pinnedGestureMatching(_ gestureID: UUID) -> PinnedGesture? {
        stateLock.withLock { state in
            guard let pinned = state.pinnedGesture,
                  pinned.gestureID == gestureID,
                  pinned.phase == .active else { return nil }
            return pinned
        }
    }

    private func beginEndingPinnedGesture(matching gestureID: UUID) -> PinnedGesture? {
        stateLock.withLock { state in
            guard var pinned = state.pinnedGesture,
                  pinned.gestureID == gestureID,
                  pinned.phase == .active else { return nil }
            pinned.phase = .endingInFlight
            state.pinnedGesture = pinned
            return pinned
        }
    }

    private func popPinnedGesture(matching gestureID: UUID) -> PinnedGesture? {
        stateLock.withLock { state in
            guard let pinned = state.pinnedGesture, pinned.gestureID == gestureID else { return nil }
            state.pinnedGesture = nil
            return pinned
        }
    }

    private func allocateSequence() -> UInt64 {
        stateLock.withLock { state in
            let current = state.nextSequence
            state.nextSequence &+= 1
            return current
        }
    }
}
