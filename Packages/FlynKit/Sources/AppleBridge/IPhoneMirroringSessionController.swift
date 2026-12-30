import CoreGraphics
import DeviceCore
import Foundation
import Media
import os

/// iPhone 投屏在原生客户端的会话生命周期状态（严格区分等待首帧、显示中、会话中断与主动停止）。
public enum IPhoneMirroringLifecycleState: Sendable, Equatable {
    case idle
    case awaitingFirstFrame(session: SessionKey)
    case displaying(
        session: SessionKey,
        frameID: UInt64,
        visualOrientation: VideoOrientation,
        displaySize: PixelSize
    )
    case interrupted(failedSession: SessionKey, reason: String)
    case stopped(lastSession: SessionKey?, reason: String)

    public var activeSession: SessionKey? {
        switch self {
        case .awaitingFirstFrame(let session), .displaying(let session, _, _, _):
            return session
        case .idle, .interrupted, .stopped:
            return nil
        }
    }

    public var isAwaitingFirstFrame: Bool {
        if case .awaitingFirstFrame = self { return true }
        return false
    }

    public var isDisplaying: Bool {
        if case .displaying = self { return true }
        return false
    }

    public var isInterrupted: Bool {
        if case .interrupted = self { return true }
        return false
    }

    public var isStopped: Bool {
        if case .stopped = self { return true }
        return false
    }
}

/// iPhone 投屏画面与控制独立判定的控制通道核实模式（ADR 0002）。
///
/// 不变量：
/// - 画面连接、首帧显示、横竖屏切换与中断恢复均只推进视频状态，绝不隐式启用控制；
/// - 无控制通道与控制通道未核实两种情况下均保持仅投屏只读状态，所有输入在分发层阻断。
public enum IPhoneMirroringControlMode: Sendable, Equatable {
    /// 无控制通道（例如纯 AirPlay 仅投屏）。
    case noControlChannel(reason: String = "未配置控制通道，当前为仅投屏模式")
    /// 存在控制通道候选或传输端已接线，但尚未通过同机或身份核实。
    case unverifiedControlChannel(
        route: IPhoneRouteKind,
        profile: CoreDeviceIdentityProfile?,
        reason: String = "控制通道尚未完成核实，保持仅投屏"
    )
    /// 控制通道已通过 `DeviceBindingVerifier` 核实（一旦发生中断、停止或换代恢复立即退回未核实状态）。
    case verifiedControlChannel(
        route: IPhoneRouteKind,
        profile: CoreDeviceIdentityProfile,
        proof: BindingProof
    )

    public var isControlVerified: Bool {
        if case .verifiedControlChannel = self { return true }
        return false
    }

    public var route: IPhoneRouteKind {
        switch self {
        case .noControlChannel:
            return .viewOnlyAirPlay
        case .unverifiedControlChannel(let route, _, _), .verifiedControlChannel(let route, _, _):
            return route
        }
    }
}

/// iPhone 投屏输入样本的方向编码语义：防止将方向旋转元数据与已旋转像素重复应用。
public enum IPhoneMirroringFrameOrientationEncoding: Sendable, Equatable {
    /// 原始解码像素缓冲保持未旋转（例如 CoreDevice `DisplayService` 横屏时仍输出竖向缓冲并附带 90°/270° 旋转角），
    /// 由渲染着色器与 `CoordinateMapper` 统一执行一次旋转并互换展示宽高。
    case unrotatedBuffer(rotationToDisplay: VideoOrientation)
    /// 发送端已将像素旋转为目标方向宽高（例如横屏 `width > height` 编码帧），
    /// 着色器附加旋转角归一为 `.portrait0`（0°），仅记录视觉方向用于状态展示，严禁二次旋转。
    case preRotatedBuffer(visualOrientation: VideoOrientation)

    public func resolve() -> (shaderOrientation: VideoOrientation, visualOrientation: VideoOrientation) {
        switch self {
        case .unrotatedBuffer(let rotation):
            return (rotation, rotation)
        case .preRotatedBuffer(let visual):
            return (.portrait0, visual)
        }
    }
}

/// 单帧 iPhone 投屏编码样本（供真实流式适配与离线确定性模拟会话共用）。
public struct IPhoneMirroringEncodedSample: Sendable, Equatable {
    public let sampleSequence: UInt64
    public let unit: EncodedVideoUnit
    public let orientationEncoding: IPhoneMirroringFrameOrientationEncoding
    public let activeCrop: NormalizedRect

    public init(
        sampleSequence: UInt64,
        unit: EncodedVideoUnit,
        orientationEncoding: IPhoneMirroringFrameOrientationEncoding = .unrotatedBuffer(rotationToDisplay: .portrait0),
        activeCrop: NormalizedRect = .full
    ) {
        self.sampleSequence = sampleSequence
        self.unit = unit
        self.orientationEncoding = orientationEncoding
        self.activeCrop = activeCrop
    }
}

/// 在建连时刻与特定会话代次永久绑定的帧投递入口：
/// - `boundSession` 在 `connect()` 或 `recover()` 创建时不可变捕获；
/// - 任何经由此入口送入的帧与异步回调均携带 `boundSession` 传递，绝不在回调中临时读取当前会话代次，
///   杜绝旧会话 A 的迟到帧被误认为新会话 B 的帧。
public final class IPhoneMirroringBoundFrameSink: Sendable {
    public let boundSession: SessionKey
    private let enqueueImpl: @Sendable (IPhoneMirroringEncodedSample) -> Bool
    private let decodeSyncImpl: @Sendable (IPhoneMirroringEncodedSample) -> Bool

    init(
        boundSession: SessionKey,
        enqueueImpl: @escaping @Sendable (IPhoneMirroringEncodedSample) -> Bool,
        decodeSyncImpl: @escaping @Sendable (IPhoneMirroringEncodedSample) -> Bool
    ) {
        self.boundSession = boundSession
        self.enqueueImpl = enqueueImpl
        self.decodeSyncImpl = decodeSyncImpl
    }

    /// 异步投递一帧样本到绑定代次的视频解码管线（未通过接收代次检查时直接返回 false）。
    @discardableResult
    public func enqueue(_ sample: IPhoneMirroringEncodedSample) -> Bool {
        enqueueImpl(sample)
    }

    /// 在绑定代次上同步完成接收代次核对与 VideoToolbox 解码（若安装了提交暂扣拦截器，解码回调将被暂扣在最终提交前）。
    @discardableResult
    public func deliverAndWaitForDecode(_ sample: IPhoneMirroringEncodedSample) -> Bool {
        decodeSyncImpl(sample)
    }
}

/// iPhone 投屏客户端当前状态快照（供原生界面与离线验收逐阶段观测）。
public struct IPhoneMirroringClientSnapshot: Sendable, Equatable {
    public let deviceID: UUID
    public let route: IPhoneRouteKind
    public let lifecycleState: IPhoneMirroringLifecycleState
    public let controlMode: IPhoneMirroringControlMode
    public let isViewOnly: Bool
    public let displayedFrame: FrameSnapshot?
    public let visualOrientation: VideoOrientation
    public let displayContentSize: PixelSize?
    public let displayAspectRatio: Double?
    public let rejectedStaleReceptionCount: UInt64
    public let rejectedStaleCommitCount: UInt64
    public let sessionSnapshot: SessionSnapshot
}

/// 单台 iPhone 投屏在原生客户端的接入控制器（连接 `AppleBridge`、`Media` 视频渲染管线与 `DeviceCore` 会话/输入边界）。
///
/// 核心保证：
/// 1. 会话代次在建连/恢复时刻固定绑定到 `IPhoneMirroringBoundFrameSink` 并随异步解码全程传递，不在回调中动态读取当前代次；
/// 2. 连接与恢复均从空画面进入 `.awaitingFirstFrame`，首帧有效提交后进入 `.displaying`；
/// 3. 同一会话代次内随帧更新方向、有效尺寸与旋转后宽高比，避免方向元数据与预旋转像素重复叠加或沿用旧尺寸；
/// 4. 中断与停止均严格遵循“先使该代次失效 → 再清除待显示帧与已呈现画面”，并保留 `.interrupted` 与 `.stopped` 的状态区别；
/// 5. 接收入口与最终显示提交双层核对代次，清屏按代次作用域限定，延迟执行的旧代次清屏绝不误清已恢复的新代次画面；
/// 6. 画面连接与控制通道核实完全独立：无控制通道或控制通道未核实时全程保持仅投屏并在操作分发层阻断全部触控与键盘输入。
public final class IPhoneMirroringSessionController: @unchecked Sendable {
    private struct FrameSyncKey: Equatable, Hashable {
        let generation: UInt64
        let frameID: UInt64
    }

    private struct VerifiedControlBindingScope: Sendable, Equatable {
        let session: SessionKey
        let connectionID: UUID
        let connectionEpoch: UInt64
    }

    private struct PipelineState {
        var lifecycle: IPhoneMirroringLifecycleState = .idle
        var controlMode: IPhoneMirroringControlMode
        var verifiedControlScope: VerifiedControlBindingScope?
        var minimumValidGeneration: UInt64 = 1
        var hasConnectedOnce: Bool = false
        var revision: UInt64 = 0
        var latestCommittedFrame: FrameSnapshot?
        var currentVisualOrientation: VideoOrientation = .unknown
        var lastSyncedFrameKey: FrameSyncKey?
        var rejectedStaleReceptionCount: UInt64 = 0
        var rejectedStaleCommitCount: UInt64 = 0
    }

    private struct RendererBox: @unchecked Sendable {
        weak var renderer: MetalVideoRenderer?
    }

    private struct MetadataSyncStreamBox: Sendable {
        var continuation: AsyncStream<FrameSnapshot>.Continuation?
        var workerTask: Task<Void, Never>?
    }

    public let deviceID: UUID
    public let session: DeviceSession
    public let frameSlot: LatestFrameSlot
    public let decoder: VideoToolboxDecoder
    public let bindingVerifier: DeviceBindingVerifier

    private let clock: any MonotonicClock
    private let timeline: EventTimeline
    private let pipelineLock: OSAllocatedUnfairLock<PipelineState>
    private let rendererLock: OSAllocatedUnfairLock<RendererBox>
    private let metadataStreamLock: OSAllocatedUnfairLock<MetadataSyncStreamBox>

    public init(
        record: DeviceRecord,
        controlMode: IPhoneMirroringControlMode = .noControlChannel(),
        initialConnection: (any ControlConnection)? = nil,
        bindingVerifier: DeviceBindingVerifier = DeviceBindingVerifier(),
        timeline: EventTimeline = EventTimeline(),
        clock: any MonotonicClock = SystemMonotonicClock(),
        initialScreenLockState: ScreenLockState = .defaultUnknown
    ) {
        // 若声明为已核验控制通道但未绑定有效打开的初始控制连接，立即降级为未核验仅投屏，防止后续挂载的新连接继承旧证明。
        let effectiveControlMode: IPhoneMirroringControlMode
        if case .verifiedControlChannel(let route, let profile, _) = controlMode,
           (initialConnection == nil || initialConnection?.isOpen == false) {
            effectiveControlMode = .unverifiedControlChannel(
                route: route,
                profile: profile,
                reason: "控制通道尚未绑定已核验连接，保持仅投屏"
            )
        } else {
            effectiveControlMode = controlMode
        }

        let isExplicitViewOnly: Bool
        let bindingRequired: Bool
        let initialCaps: Capabilities

        switch effectiveControlMode {
        case .noControlChannel(let reason):
            isExplicitViewOnly = true
            bindingRequired = false
            initialCaps = Capabilities.viewOnly(reason: reason)
        case .unverifiedControlChannel(let route, let profile, _):
            isExplicitViewOnly = false
            bindingRequired = true
            var caps = bindingVerifier.buildCapabilities(
                route: route,
                profile: profile,
                hasVerifiedBinding: false
            )
            caps.video = .unavailable(reason: "等待投屏连接")
            caps.capture = .unavailable(reason: "尚未收到首帧")
            initialCaps = caps
        case .verifiedControlChannel(let route, let profile, _):
            isExplicitViewOnly = false
            bindingRequired = true
            var caps = bindingVerifier.buildCapabilities(
                route: route,
                profile: profile,
                hasVerifiedBinding: true
            )
            caps.video = .unavailable(reason: "等待投屏连接")
            caps.capture = .unavailable(reason: "尚未收到首帧")
            initialCaps = caps
        }

        let createdSession = DeviceSession(
            record: record,
            isViewOnly: isExplicitViewOnly,
            bindingRequired: bindingRequired,
            authorizationPolicy: .authorizedUntilRevoked,
            initialCapabilities: initialCaps,
            initialTier: .control,
            activeOwner: .localUser,
            initialScreenLockState: initialScreenLockState,
            clock: clock,
            initialConnection: initialConnection
        )
        let initialPermit = createdSession.currentPermitSnapshot
        let resolvedControlMode: IPhoneMirroringControlMode
        let verifiedScope: VerifiedControlBindingScope?
        if case .verifiedControlChannel(let route, let profile, _) = effectiveControlMode {
            if let boundConnID = initialPermit.activeConnectionID {
                resolvedControlMode = effectiveControlMode
                verifiedScope = VerifiedControlBindingScope(
                    session: initialPermit.session,
                    connectionID: boundConnID,
                    connectionEpoch: initialPermit.connectionEpoch
                )
            } else {
                // 若传入连接因被他机占用等原因未能实际挂载至本会话，立即降级为未核验仅投屏。
                resolvedControlMode = .unverifiedControlChannel(
                    route: route,
                    profile: profile,
                    reason: "控制通道尚未绑定已核验连接，保持仅投屏"
                )
                verifiedScope = nil
            }
        } else {
            resolvedControlMode = effectiveControlMode
            verifiedScope = nil
        }

        let slot = LatestFrameSlot(deviceID: record.id)
        let initialSessionKey = initialPermit.session
        let createdDecoder = VideoToolboxDecoder(
            deviceID: record.id,
            initialSession: initialSessionKey,
            frameSlot: slot,
            clock: clock
        )

        self.deviceID = record.id
        self.session = createdSession
        self.frameSlot = slot
        self.decoder = createdDecoder
        self.bindingVerifier = bindingVerifier
        self.clock = clock
        self.timeline = timeline
        self.pipelineLock = OSAllocatedUnfairLock(
            initialState: PipelineState(
                lifecycle: .idle,
                controlMode: resolvedControlMode,
                verifiedControlScope: verifiedScope,
                minimumValidGeneration: initialSessionKey.generation
            )
        )
        self.rendererLock = OSAllocatedUnfairLock(initialState: RendererBox(renderer: nil))
        self.metadataStreamLock = OSAllocatedUnfairLock(initialState: MetadataSyncStreamBox())

        startOrderedMetadataSyncLoop()
        wireFrameCommitObserver()
    }

    deinit {
        let box = metadataStreamLock.withLock { state -> MetadataSyncStreamBox in
            let current = state
            state.continuation = nil
            state.workerTask = nil
            return current
        }
        box.continuation?.finish()
        box.workerTask?.cancel()
    }

    /// 挂载原生 `MetalVideoRenderer`，使会话失效与清屏同步推进显示端代次门禁。
    public func attachRenderer(_ renderer: MetalVideoRenderer?) {
        rendererLock.withLock { $0.renderer = renderer }
    }

    /// 读取当前客户端投屏与会话的完整快照。
    public var currentSnapshot: IPhoneMirroringClientSnapshot {
        let sessionSnap = session.currentSnapshot
        let now = clock.nowNanoseconds()
        return pipelineLock.withLock { state in
            let displayed = state.latestCommittedFrame
            let contentSize = displayed?.displayContentPixelSize
            let effectiveViewOnly = sessionSnap.isEffectiveViewOnly || sessionSnap.bindingProof?.isValid(at: now) != true
            return IPhoneMirroringClientSnapshot(
                deviceID: deviceID,
                route: state.controlMode.route,
                lifecycleState: state.lifecycle,
                controlMode: state.controlMode,
                isViewOnly: effectiveViewOnly,
                displayedFrame: displayed,
                visualOrientation: state.currentVisualOrientation,
                displayContentSize: contentSize,
                displayAspectRatio: contentSize?.aspectRatio,
                rejectedStaleReceptionCount: state.rejectedStaleReceptionCount,
                rejectedStaleCommitCount: state.rejectedStaleCommitCount,
                sessionSnapshot: sessionSnap
            )
        }
    }

    /// 建立模拟或真实 iPhone 投屏连接：返回与本次会话代次永久绑定的帧入口，进入等待首帧状态（画面为空），不启用未核实控制。
    public func connect() async -> IPhoneMirroringBoundFrameSink {
        await beginConnection(recovering: false)
    }

    public func recover() async -> IPhoneMirroringBoundFrameSink {
        await beginConnection(recovering: true)
    }

    // 在进入设备 actor 前固定版本；停止、中断或其他连接已提交时只返回失效入口。
    func beginConnection(
        recovering: Bool,
        beforeCommit: (@Sendable () async -> Void)? = nil
    ) async -> IPhoneMirroringBoundFrameSink {
        let revision = pipelineLock.withLock { $0.revision }
        if let beforeCommit { await beforeCommit() }
        let sink = await commitConnection(on: session, revision: revision, recovering: recovering)
        await flushRendererIsolationOnMainActorIfAttached()
        return sink
    }

    // 生命周期与元数据写入共用 DeviceSession 的隔离域。以下提交没有跨 actor 挂起点。
    private func commitConnection(
        on session: isolated DeviceSession, revision: UInt64, recovering: Bool
    ) -> IPhoneMirroringBoundFrameSink {
        let prior = pipelineLock.withLock { $0 }
        guard prior.revision == revision else {
            return makeBoundSink(for: SessionKey(deviceID: deviceID, generation: 0))
        }
        var mode = prior.controlMode
        var scope = prior.verifiedControlScope
        let replacing = recovering || prior.hasConnectedOnce || prior.lifecycle.isStopped || prior.lifecycle.isInterrupted
        if replacing, case .verifiedControlChannel(let route, let profile, _) = mode {
            mode = .unverifiedControlChannel(route: route, profile: profile, reason: "换代后需重新核实控制通道")
            scope = nil
        }
        let boundSession: SessionKey
        if replacing {
            let minimum = max(prior.minimumValidGeneration, (prior.lifecycle.activeSession?.generation ?? 0) + 1)
            boundSession = session.beginRecoveredSessionAwaitingFirstFrame(
                minimumGeneration: minimum,
                capabilities: buildCapabilitiesForAwaitingFirstFrame(controlMode: mode)
            )
        } else {
            boundSession = session.currentSessionKey()
        }
        let appliedMode = applyIndependentControlGate(
            on: session,
            for: mode,
            verifiedScope: scope,
            sessionHasFreshFrame: false
        )
        let finalScope = appliedMode.isControlVerified ? scope : nil

        pipelineLock.withLock { [appliedMode, finalScope] state in
            state.revision += 1
            state.controlMode = appliedMode
            state.verifiedControlScope = finalScope
            state.hasConnectedOnce = true
            state.minimumValidGeneration = max(state.minimumValidGeneration, boundSession.generation)
            state.lifecycle = .awaitingFirstFrame(session: boundSession)
            state.latestCommittedFrame = nil
            state.currentVisualOrientation = .unknown
            state.lastSyncedFrameKey = nil
        }

        if boundSession.generation > 1 {
            let priorGen = boundSession.generation &- 1
            frameSlot.invalidateSession(throughGeneration: priorGen)
            rendererLock.withLock { $0.renderer }?.invalidateDisplay(throughGeneration: priorGen)
        }
        decoder.reset(for: boundSession, clearDisplayedFrame: true)

        timeline.record(
            deviceID: deviceID,
            sessionGeneration: boundSession.generation,
            category: "IPhoneMirroring",
            level: .info,
            message: "iPhone 投屏会话已连接（代次 #\(boundSession.generation)），等待首帧"
        )
        return makeBoundSink(for: boundSession)
    }

    /// 模拟或处理投屏会话中断：
    /// 1. 先使当前代次在控制器、`LatestFrameSlot`、`MetalVideoRenderer`、`VideoToolboxDecoder` 与 `DeviceSession` 全面失效；
    /// 2. 再清除待显示帧与已呈现画面，保留 `.interrupted` 状态（区别于 `.stopped`），任何已核实控制同时失效。
    public func interrupt(reason: String = "iPhone 投屏连接中断") async {
        await interrupt(on: session, reason: reason)
        await flushRendererIsolationOnMainActorIfAttached()
    }

    private func interrupt(on session: isolated DeviceSession, reason: String) {
        guard !pipelineLock.withLock({ $0.lifecycle.isStopped }) else { return }
        // 输入执行器不受 actor 隔离，必须先同步撤权，再等待媒体清理。
        _ = session.invalidateSessionAndBeginReconnect(
            reason: reason,
            recoverable: true,
            keepVideoFrozen: false
        )
        let invalidatedGen = pipelineLock.withLock { state -> UInt64 in
            state.revision += 1
            let activeGen = state.lifecycle.activeSession?.generation ?? state.minimumValidGeneration
            let failedSession = state.lifecycle.activeSession ?? SessionKey(deviceID: deviceID, generation: activeGen)
            state.minimumValidGeneration = max(state.minimumValidGeneration, activeGen &+ 1)
            state.lifecycle = .interrupted(failedSession: failedSession, reason: reason)
            state.latestCommittedFrame = nil
            state.currentVisualOrientation = .unknown
            state.lastSyncedFrameKey = nil
            if case .verifiedControlChannel(let route, let profile, _) = state.controlMode {
                state.controlMode = .unverifiedControlChannel(
                    route: route,
                    profile: profile,
                    reason: "会话中断后需重新核实控制通道，保持仅投屏"
                )
            }
            state.verifiedControlScope = nil
            return activeGen
        }

        // 按序使显示提交层、最新帧槽与解码器失效并清屏（仅清除 <= invalidatedGen 的画面）。
        frameSlot.invalidateSession(throughGeneration: invalidatedGen)
        rendererLock.withLock { $0.renderer }?.invalidateDisplay(throughGeneration: invalidatedGen)
        decoder.invalidateSession(throughGeneration: invalidatedGen, clearDisplayedFrame: true)

        let currentControlMode = pipelineLock.withLock { $0.controlMode }
        _ = applyIndependentControlGate(
            on: session,
            for: currentControlMode,
            verifiedScope: nil,
            sessionHasFreshFrame: false
        )

        timeline.record(
            deviceID: deviceID,
            sessionGeneration: invalidatedGen,
            category: "IPhoneMirroring",
            level: .warning,
            message: "iPhone 投屏会话 #\(invalidatedGen) 已中断并清空画面"
        )
    }

    /// 主动停止投屏：先使当前代次失效，再清空待显示帧与已呈现画面，进入 `.stopped` 状态（停止的会话无法再更新画面）。
    public func stop(reason: String = "已主动停止 iPhone 投屏") async {
        await stop(on: session, reason: reason)
        await flushRendererIsolationOnMainActorIfAttached()
    }

    private func stop(on session: isolated DeviceSession, reason: String) {
        session.stopMirroring(reason: reason)
        let stoppedGen = pipelineLock.withLock { state -> UInt64 in
            state.revision += 1
            let activeGen = state.lifecycle.activeSession?.generation ?? state.minimumValidGeneration
            let lastSession = state.lifecycle.activeSession ?? (
                state.hasConnectedOnce ? SessionKey(deviceID: deviceID, generation: activeGen) : nil
            )
            state.minimumValidGeneration = max(state.minimumValidGeneration, activeGen &+ 1)
            state.lifecycle = .stopped(lastSession: lastSession, reason: reason)
            state.latestCommittedFrame = nil
            state.currentVisualOrientation = .unknown
            state.lastSyncedFrameKey = nil
            if case .verifiedControlChannel(let route, let profile, _) = state.controlMode {
                state.controlMode = .unverifiedControlChannel(
                    route: route,
                    profile: profile,
                    reason: "投屏已停止，原控制核实已失效"
                )
            }
            state.verifiedControlScope = nil
            return activeGen
        }

        frameSlot.invalidateSession(throughGeneration: stoppedGen)
        rendererLock.withLock { $0.renderer }?.invalidateDisplay(throughGeneration: stoppedGen)
        decoder.invalidateSession(throughGeneration: stoppedGen, clearDisplayedFrame: true)
        decoder.invalidate(clearDisplayedFrame: false)

        timeline.record(
            deviceID: deviceID,
            sessionGeneration: stoppedGen,
            category: "IPhoneMirroring",
            level: .info,
            message: "iPhone 投屏已主动停止（最后代次 #\(stoppedGen)），画面已清空"
        )
    }

    /// 执行按代次作用域限定的清屏操作（例如旧会话 A 的异步清理回调延迟到达）：
    /// 仅当当前画面代次 `<= staleGeneration` 时清屏，若已切入新会话 B（`generation > staleGeneration`）则严禁误清 B。
    public func performScopedClear(throughGeneration staleGeneration: UInt64) async {
        await performScopedClear(on: session, throughGeneration: staleGeneration)
        await flushRendererIsolationOnMainActorIfAttached()
    }

    private func flushRendererIsolationOnMainActorIfAttached() async {
        guard let renderer = rendererLock.withLock({ $0.renderer }) else { return }
        await MainActor.run {
            renderer.syncDisplayIsolationOnMainThread()
        }
    }

    private func performScopedClear(on session: isolated DeviceSession, throughGeneration staleGeneration: UInt64) {
        guard let active = pipelineLock.withLock({ $0.lifecycle.activeSession }),
              active.generation <= staleGeneration,
              session.currentSessionKey() == active else { return }
        interrupt(on: session, reason: "会话 #\(active.generation) 作用域清理")
    }

    /// 通过绑定帧入口投递一帧样本、完成解码，并将有效帧元数据按序同步至 `DeviceSession`。
    /// 若该帧被暂扣在提交拦截器或因代次失效被丢弃，会准确反映在返回值与快照状态中。
    @discardableResult
    public func deliverSample(
        _ sample: IPhoneMirroringEncodedSample,
        via sink: IPhoneMirroringBoundFrameSink
    ) async -> Bool {
        let acceptedAtReception = sink.deliverAndWaitForDecode(sample)
        guard acceptedAtReception else {
            return false
        }
        return await syncLatestCommittedFrameToSessionIfMatching(expectedSession: sink.boundSession)
    }

    /// 当测试手动释放一条此前被暂扣在提交拦截器中的解码回调后，同步更新 `DeviceSession` 元数据（若该帧通过最终代次检查）。
    @discardableResult
    public func reconcileAfterManualCommitRelease(expectedSession: SessionKey? = nil) async -> Bool {
        let targetSession = expectedSession ?? pipelineLock.withLock { $0.lifecycle.activeSession }
        guard let targetSession else { return false }
        return await syncLatestCommittedFrameToSessionIfMatching(expectedSession: targetSession)
    }

    // MARK: - Private Helpers

    private func startOrderedMetadataSyncLoop() {
        let (stream, continuation) = AsyncStream.makeStream(of: FrameSnapshot.self)
        let worker = Task { [weak self] in
            for await snapshot in stream {
                guard !Task.isCancelled, let self else { break }
                _ = await self.syncSnapshotToDeviceSessionIfNeeded(snapshot)
            }
        }
        metadataStreamLock.withLock { state in
            state.continuation = continuation
            state.workerTask = worker
        }
    }

    private func wireFrameCommitObserver() {
        frameSlot.setOnFrameAvailable { [weak self] snapshot in
            self?.handleFramePublishedToSlot(snapshot)
        }
    }

    private func handleFramePublishedToSlot(_ snapshot: FrameSnapshot) {
        let slotVisualOrientation = frameSlot.readLatest()?.visualOrientation ?? snapshot.orientation
        let commitDecision = pipelineLock.withLock { state -> (accepted: Bool, staleGen: UInt64) in
            guard snapshot.session.deviceID == deviceID,
                  snapshot.session.generation >= state.minimumValidGeneration,
                  state.lifecycle.activeSession == snapshot.session else {
                state.rejectedStaleCommitCount &+= 1
                return (false, snapshot.session.generation)
            }

            state.latestCommittedFrame = snapshot
            state.currentVisualOrientation = slotVisualOrientation
            state.lifecycle = .displaying(
                session: snapshot.session,
                frameID: snapshot.frameID,
                visualOrientation: slotVisualOrientation,
                displaySize: snapshot.displayContentPixelSize
            )
            return (true, snapshot.session.generation)
        }

        if commitDecision.accepted {
            _ = metadataStreamLock.withLock { $0.continuation }?.yield(snapshot)
        } else {
            frameSlot.invalidateSession(throughGeneration: commitDecision.staleGen)
            rendererLock.withLock { $0.renderer }?.invalidateDisplay(throughGeneration: commitDecision.staleGen)
        }
    }

    private func syncLatestCommittedFrameToSessionIfMatching(expectedSession: SessionKey) async -> Bool {
        let committed = pipelineLock.withLock { state -> FrameSnapshot? in
            guard state.lifecycle.activeSession == expectedSession,
                  let frame = state.latestCommittedFrame,
                  frame.session == expectedSession else {
                return nil
            }
            return frame
        }
        guard let committed else {
            return false
        }
        return await syncSnapshotToDeviceSessionIfNeeded(committed)
    }

    @discardableResult
    func syncSnapshotToDeviceSessionIfNeeded(_ committed: FrameSnapshot) async -> Bool {
        await commitMetadata(committed, on: session)
    }

    private func commitMetadata(_ committed: FrameSnapshot, on session: isolated DeviceSession) -> Bool {
        guard session.currentSessionKey() == committed.session else { return false }
        let syncKey = FrameSyncKey(generation: committed.session.generation, frameID: committed.frameID)
        let claim = pipelineLock.withLock { state -> (valid: Bool, alreadySynced: Bool) in
            guard committed.session.generation >= state.minimumValidGeneration,
                  state.lifecycle.activeSession == committed.session else {
                return (false, false)
            }
            if let last = state.lastSyncedFrameKey,
               last.generation == syncKey.generation,
               last.frameID >= syncKey.frameID {
                return (true, true)
            }
            return (true, false)
        }

        guard claim.valid else { return false }
        if claim.alreadySynced { return true }

        let accepted = session.acceptFrameMetadata(
            session: committed.session,
            frameID: committed.frameID,
            sourceSize: committed.sourceSize,
            orientation: committed.orientation,
            activeCrop: committed.activeCrop,
            receivedAtNanoseconds: committed.receivedAtNanoseconds
        )
        guard accepted != nil else { return false }
        let (mode, scope) = pipelineLock.withLock { state -> (IPhoneMirroringControlMode, VerifiedControlBindingScope?) in
            state.lastSyncedFrameKey = syncKey
            return (state.controlMode, state.verifiedControlScope)
        }
        let updatedMode = applyIndependentControlGate(
            on: session,
            for: mode,
            verifiedScope: scope,
            sessionHasFreshFrame: true
        )
        if !updatedMode.isControlVerified && mode.isControlVerified {
            pipelineLock.withLock { state in
                state.controlMode = updatedMode
                state.verifiedControlScope = nil
            }
        }
        return true
    }

    /// 解码器与会话分别分配几何代次。只对同一帧、同一画布的真实回执转换编号。
    public func recordPresentation(_ receipt: PresentationReceipt) async -> Bool {
        await recordPresentation(receipt, on: session)
    }

    private func recordPresentation(_ receipt: PresentationReceipt, on session: isolated DeviceSession) -> Bool {
        guard let source = frameSlot.readLatest()?.snapshot,
              source.session == receipt.session, source.frameID == receipt.frameID,
              source.geometryID == receipt.geometryID, source.producedAtNanoseconds == receipt.producedAtNanoseconds,
              session.currentSnapshot.expectedSurfaceBinding == receipt.binding,
              commitMetadata(source, on: session),
              let frame = session.currentSnapshot.latestFrame,
              frame.session == source.session, frame.frameID == source.frameID,
              frame.sourceSize == source.sourceSize, frame.orientation == source.orientation,
              frame.activeCrop == source.activeCrop else { return false }
        return session.recordPresentation(PresentationReceipt(
            binding: receipt.binding, session: receipt.session, frameID: receipt.frameID,
            geometryID: frame.geometryID, producedAtNanoseconds: receipt.producedAtNanoseconds,
            submittedAtNanoseconds: receipt.submittedAtNanoseconds,
            presentedAtNanoseconds: receipt.presentedAtNanoseconds,
            callbackObservedAtNanoseconds: receipt.callbackObservedAtNanoseconds
        ))
    }

    private func makeBoundSink(for boundSession: SessionKey) -> IPhoneMirroringBoundFrameSink {
        IPhoneMirroringBoundFrameSink(
            boundSession: boundSession,
            enqueueImpl: { [weak self] sample in
                guard let self else { return false }
                return self.receiveSample(sample, boundSession: boundSession, synchronousDecode: false)
            },
            decodeSyncImpl: { [weak self] sample in
                guard let self else { return false }
                return self.receiveSample(sample, boundSession: boundSession, synchronousDecode: true)
            }
        )
    }

    private func receiveSample(
        _ sample: IPhoneMirroringEncodedSample,
        boundSession: SessionKey,
        synchronousDecode: Bool
    ) -> Bool {
        let resolved = sample.orientationEncoding.resolve()
        let accepted = pipelineLock.withLock { state -> Bool in
            guard boundSession.deviceID == deviceID,
                  boundSession.generation >= state.minimumValidGeneration,
                  state.lifecycle.activeSession == boundSession else {
                state.rejectedStaleReceptionCount &+= 1
                return false
            }
            return true
        }
        guard accepted else {
            return false
        }

        if synchronousDecode {
            decoder.decodeSynchronously(
                sample.unit,
                for: boundSession,
                orientation: resolved.shaderOrientation,
                visualOrientation: resolved.visualOrientation,
                activeCrop: sample.activeCrop
            )
        } else {
            decoder.enqueue(
                sample.unit,
                for: boundSession,
                orientation: resolved.shaderOrientation,
                visualOrientation: resolved.visualOrientation,
                activeCrop: sample.activeCrop
            )
        }
        return true
    }

    private func buildCapabilitiesForAwaitingFirstFrame(controlMode: IPhoneMirroringControlMode) -> Capabilities {
        var caps: Capabilities
        switch controlMode {
        case .noControlChannel(let reason):
            caps = Capabilities.viewOnly(reason: reason)
        case .unverifiedControlChannel(let route, let profile, let reason):
            caps = bindingVerifier.buildCapabilities(route: route, profile: profile, hasVerifiedBinding: false)
            if !caps.tap.isAvailable {
                let blocked = CapabilityState.unavailable(reason: reason)
                caps.tap = blocked
                caps.drag = blocked
                caps.hold = blocked
                caps.home = blocked
                caps.back = blocked
                caps.keyboard = blocked
                caps.text = blocked
            }
        case .verifiedControlChannel(let route, let profile, _):
            caps = bindingVerifier.buildCapabilities(route: route, profile: profile, hasVerifiedBinding: true)
        }
        caps.video = .unavailable(reason: "等待投屏首帧")
        caps.capture = .unavailable(reason: "尚未收到首帧")
        return caps
    }

    @discardableResult
    private func applyIndependentControlGate(
        on session: isolated DeviceSession,
        for controlMode: IPhoneMirroringControlMode,
        verifiedScope: VerifiedControlBindingScope?,
        sessionHasFreshFrame: Bool
    ) -> IPhoneMirroringControlMode {
        let permitSnap = session.currentPermitSnapshot
        let isExplicitlyDisabledOrFaulted: Bool
        switch permitSnap.controlState {
        case .disabled, .fault:
            isExplicitlyDisabledOrFaulted = true
        case .awaitingBinding, .awaitingAuthorization, .ready:
            isExplicitlyDisabledOrFaulted = false
        }

        switch controlMode {
        case .noControlChannel:
            // DeviceSession 已处于 isViewOnly == true，控制状态恒为 .disabled 且全部输入在分发层被 .viewOnlyBlocked 阻断。
            return controlMode

        case .unverifiedControlChannel(let route, let profile, let reason):
            guard !isExplicitlyDisabledOrFaulted else { return controlMode }
            var caps = bindingVerifier.buildCapabilities(route: route, profile: profile, hasVerifiedBinding: false)
            let blocked = CapabilityState.unavailable(reason: reason)
            caps.tap = blocked
            caps.drag = blocked
            caps.hold = blocked
            caps.home = blocked
            caps.back = blocked
            caps.keyboard = blocked
            caps.text = blocked
            caps.video = sessionHasFreshFrame ? .available : .unavailable(reason: "等待视频流")
            caps.capture = sessionHasFreshFrame ? .available : .unavailable(reason: "尚未收到画面")
            _ = session.disableControl(
                reason: reason,
                capabilities: caps,
                controlState: .awaitingBinding(reason: reason)
            )
            return controlMode

        case .verifiedControlChannel(let route, let profile, let proof):
            // P0-3：同机证明严格绑定核验时固定的 (session, connectionID, connectionEpoch)，
            // 连接缺失或已被替换为新连接时立即降级为未核验，绝不将旧证明安装到未核验的新连接。
            guard let scope = verifiedScope,
                  let activeConnID = permitSnap.activeConnectionID,
                  scope.session == permitSnap.session,
                  scope.connectionID == activeConnID,
                  scope.connectionEpoch == permitSnap.connectionEpoch else {
                let reason = "控制连接已变更或未绑定，需重新完成同机核对"
                let downgraded = IPhoneMirroringControlMode.unverifiedControlChannel(
                    route: route,
                    profile: profile,
                    reason: reason
                )
                if !isExplicitlyDisabledOrFaulted {
                    var caps = bindingVerifier.buildCapabilities(route: route, profile: profile, hasVerifiedBinding: false)
                    let blocked = CapabilityState.unavailable(reason: reason)
                    caps.tap = blocked
                    caps.drag = blocked
                    caps.hold = blocked
                    caps.home = blocked
                    caps.back = blocked
                    caps.keyboard = blocked
                    caps.text = blocked
                    caps.video = sessionHasFreshFrame ? .available : .unavailable(reason: "等待视频流")
                    caps.capture = sessionHasFreshFrame ? .available : .unavailable(reason: "尚未收到画面")
                    _ = session.disableControl(
                        reason: reason,
                        capabilities: caps,
                        controlState: .awaitingBinding(reason: reason)
                    )
                }
                return downgraded
            }

            guard proof.isValid(at: clock.nowNanoseconds()) else {
                let reason = "同机核对证明已过期，保持仅投屏"
                let downgraded = IPhoneMirroringControlMode.unverifiedControlChannel(
                    route: route,
                    profile: profile,
                    reason: reason
                )
                if !isExplicitlyDisabledOrFaulted {
                    var caps = bindingVerifier.buildCapabilities(route: route, profile: profile, hasVerifiedBinding: false)
                    caps.video = sessionHasFreshFrame ? .available : .unavailable(reason: "等待视频流")
                    caps.capture = sessionHasFreshFrame ? .available : .unavailable(reason: "尚未收到画面")
                    _ = session.disableControl(
                        reason: reason,
                        capabilities: caps,
                        controlState: .awaitingBinding(reason: reason)
                    )
                }
                return downgraded
            }

            // P1-2：仅在等待首帧/等待绑定（.awaitingBinding）路径经 expectedStateRevision + requireAwaitingBinding 启控，
            // 普通后续帧严禁提升控制权限或覆盖显式 disableControl()。
            if sessionHasFreshFrame, case .awaitingBinding = permitSnap.controlState {
                let caps = bindingVerifier.buildCapabilities(route: route, profile: profile, hasVerifiedBinding: true)
                if session.setBindingProof(
                    proof,
                    expectedSession: scope.session,
                    expectedConnectionEpoch: scope.connectionEpoch
                ) {
                    let afterProofSnap = session.currentPermitSnapshot
                    if afterProofSnap.session == scope.session,
                       afterProofSnap.connectionEpoch == scope.connectionEpoch,
                       case .awaitingBinding = afterProofSnap.controlState {
                        _ = session.enableControl(
                            capabilities: caps,
                            expectedSession: scope.session,
                            expectedConnectionEpoch: scope.connectionEpoch,
                            expectedStateRevision: afterProofSnap.stateRevision,
                            requireAwaitingBinding: true
                        )
                    }
                }
            }
            return controlMode
        }
    }
}
