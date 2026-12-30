import CoreGraphics
import CoreMedia
import CoreVideo
import DeviceCore
import Foundation
import Media
import Metal
import VideoToolbox
import os

/// Android USB 设备授权分流状态（AC-01 / PM ②）。
public enum AndroidUsbAuthorizationState: Sendable, Equatable, Hashable {
    case authorized
    case unauthorized
    case unavailable(AdbDeviceState)

    public init(adbState: AdbDeviceState) {
        switch adbState {
        case .device:
            self = .authorized
        case .unauthorized:
            self = .unauthorized
        case .offline, .recovery, .unknown:
            self = .unavailable(adbState)
        }
    }

    public var isAuthorized: Bool {
        if case .authorized = self { return true }
        return false
    }
}

/// Android USB 设备在原生客户端的投屏生命周期阶段。
public enum AndroidUsbCastingPhase: Sendable, Equatable {
    case discovered
    case blockedUnauthorized
    case blockedUnavailable(reason: String)
    case starting(session: SessionKey)
    case casting(session: SessionKey)
    case disconnected(lastSession: SessionKey?, reason: String)
    case stopped(lastSession: SessionKey?)

    /// 是否已进入启动或投屏状态（未授权设备在全生命周期中该值必须恒为 `false`）。
    public var isEnteringOrActiveCasting: Bool {
        switch self {
        case .starting, .casting:
            return true
        case .discovered, .blockedUnauthorized, .blockedUnavailable, .disconnected, .stopped:
            return false
        }
    }
}

/// 原生客户端发现并绑定的 Android USB 设备项。
public struct AndroidUsbDiscoveredDevice: Sendable, Equatable, Identifiable {
    public var id: UUID { deviceID }
    public let deviceID: UUID
    public var deviceTag: String
    public var record: DeviceRecord
    public var adbState: AdbDeviceState
    public var authorizationState: AndroidUsbAuthorizationState
    public var castingPhase: AndroidUsbCastingPhase
    public var activeSession: SessionKey?
    public var activeScidHex: String?
    public var latestDisplaySize: PixelSize?

    public init(
        deviceID: UUID,
        deviceTag: String,
        record: DeviceRecord,
        adbState: AdbDeviceState,
        authorizationState: AndroidUsbAuthorizationState,
        castingPhase: AndroidUsbCastingPhase,
        activeSession: SessionKey? = nil,
        activeScidHex: String? = nil,
        latestDisplaySize: PixelSize? = nil
    ) {
        self.deviceID = deviceID
        self.deviceTag = deviceTag
        self.record = record
        self.adbState = adbState
        self.authorizationState = authorizationState
        self.castingPhase = castingPhase
        self.activeSession = activeSession
        self.activeScidHex = activeScidHex
        self.latestDisplaySize = latestDisplaySize
    }
}

/// 按时间序记录的单步状态变迁轨迹（防止只看最终态漏掉未授权设备短暂进入投屏 · PM 风险 1）。
public struct AndroidUsbStateTransition: Sendable, Equatable {
    public let sequence: UInt64
    public let deviceID: UUID
    public let deviceTag: String
    public let fromPhase: AndroidUsbCastingPhase?
    public let toPhase: AndroidUsbCastingPhase
    public let authorizationState: AndroidUsbAuthorizationState
    public let timestampNanoseconds: UInt64
}

/// 视频会话启动审计记录（未授权设备必须保持 0 条启动记录）。
public struct AndroidUsbSessionLaunchRecord: Sendable, Equatable {
    public let sequence: UInt64
    public let deviceID: UUID
    public let deviceTag: String
    public let session: SessionKey
    public let scidHex: String
    public let ownedResourceIDs: [String]
    public let borrowedSharedResourceIDs: [String]
    public let timestampNanoseconds: UInt64
}

/// 发起 USB 投屏请求的结果。
public enum AndroidUsbStartOutcome: Sendable, Equatable {
    case started(session: SessionKey, scidHex: String)
    case alreadyCasting(session: SessionKey)
    case blockedUnauthorized(deviceID: UUID)
    case blockedUnavailable(deviceID: UUID, reason: String)
    case deviceNotFound(deviceID: UUID)
}

/// 单会话独占资源声明规格（支持离线模拟资源预设归属与释放回调注入）。
public struct AndroidExclusiveResourceSpec: Sendable {
    public let resourceID: String
    public let kind: AndroidResourceKind
    public let label: String
    public let onRelease: (@Sendable () -> Void)?

    public init(
        resourceID: String,
        kind: AndroidResourceKind,
        label: String,
        onRelease: (@Sendable () -> Void)? = nil
    ) {
        self.resourceID = resourceID
        self.kind = kind
        self.label = label
        self.onRelease = onRelease
    }
}

/// Android USB 单会话视频流传输抽象（按 `SessionKey(deviceID, generation)` 独立创建，支持脱敏协议回放与模拟传输注入）。
public protocol AndroidUsbStreamTransport: AnyObject, Sendable {
    var deviceID: UUID { get }
    var session: SessionKey { get }
    var scidHex: String { get }

    /// 返回本会话需要独占登记的资源清单（在启动传输前按会话代次写入 `AndroidUsbResourceTracker`）。
    func exclusiveResourceSpecs() -> [AndroidExclusiveResourceSpec]

    /// 启动本代次视频流接收。解码产出的每一帧必须携带本传输绑定的原始会话信息回调给上层。
    func start(
        onFrameDecoded: @escaping @Sendable (PresentedFrame, String?) -> Void,
        onStreamInterrupted: @escaping @Sendable (String) -> Void
    ) throws

    /// 停止接收本代次的后续流与回调。
    func stop()
}

/// 基于已批准 `scrcpy 5.0.1` 协议（`ScrcpyStreamDemuxer`）与 `VideoToolboxDecoder` 的离线 USB 视频传输实现。
///
/// 特点：
/// - 0 外部子进程、0 真机 `adb` 调用；
/// - 完整运行 `ScrcpyStreamDemuxer`（64B 设备名 + 4B codec + 12B 初始会话包 + 12B 媒体包 + 流中旋转 `sessionSizeChanged` 包）
///   与 `VideoToolboxDecoder` 硬件解码（产出真实 NV12 `CVPixelBuffer`）；
/// - 支持捕获旧会话已解码的在途回调闭包，用于确定性重现重连首帧前/后的迟到回调竞态（AC-04 / PM 风险 3）。
public final class ReplayScrcpyUsbStreamTransport: AndroidUsbStreamTransport, @unchecked Sendable {
    public let deviceID: UUID
    public let session: SessionKey
    public let scidHex: String

    private struct RuntimeState {
        var isStarted: Bool = false
        var isStopped: Bool = false
        var expectedStreamSize: PixelSize? = nil
        var activeFrameTag: String? = nil
        var lastDecodedFrame: PresentedFrame? = nil
        var onFrameDecoded: (@Sendable (PresentedFrame, String?) -> Void)? = nil
        var onStreamInterrupted: (@Sendable (String) -> Void)? = nil
    }

    private let ioQueue: DispatchQueue
    private let transportSlot: LatestFrameSlot
    private let decoder: VideoToolboxDecoder
    private var demuxer = ScrcpyStreamDemuxer()
    private let stateLock = OSAllocatedUnfairLock(initialState: RuntimeState())
    private let customResourceReleaseHook: (@Sendable (String, AndroidResourceKind, SessionKey) -> Void)?

    public init(
        deviceID: UUID,
        session: SessionKey,
        scidHex: String,
        clock: any MonotonicClock = SystemMonotonicClock(),
        onResourceReleased: (@Sendable (String, AndroidResourceKind, SessionKey) -> Void)? = nil
    ) {
        self.deviceID = deviceID
        self.session = session
        self.scidHex = scidHex
        self.customResourceReleaseHook = onResourceReleased
        self.ioQueue = DispatchQueue(
            label: "com.flyn.android.usb.replay.\(deviceID.uuidString).gen\(session.generation)",
            qos: .userInteractive
        )
        let slot = LatestFrameSlot(deviceID: deviceID)
        slot.advanceWatermark(sessionGeneration: session.generation, formatGeneration: 0, clearExistingFrame: true)
        self.transportSlot = slot
        self.decoder = VideoToolboxDecoder(
            deviceID: deviceID,
            initialSession: session,
            frameSlot: slot,
            clock: clock
        )
    }

    public static func standardResourceIDs(for session: SessionKey, scidHex: String) -> [(id: String, kind: AndroidResourceKind, label: String)] {
        let prefix = "dev-\(session.deviceID.uuidString.prefix(8)).gen-\(session.generation)"
        return [
            (
                id: "\(prefix).jar.flyn-scrcpy-server-\(scidHex).jar",
                kind: .remoteTemporaryJar,
                label: "按会话隔离远端临时 jar (\(scidHex))"
            ),
            (
                id: "\(prefix).reverse.localabstract:scrcpy_\(scidHex)",
                kind: .adbReverseTunnel,
                label: "单会话 ADB reverse 隧道 (scrcpy_\(scidHex))"
            ),
            (
                id: "\(prefix).socket.loopback-video-\(scidHex)",
                kind: .loopbackVideoSocket,
                label: "单会话本机回环视频套接字 (\(scidHex))"
            ),
            (
                id: "\(prefix).process.scrcpy-server-\(scidHex)",
                kind: .scrcpyServerProcess,
                label: "单会话 scrcpy-server 进程句柄 (\(scidHex))"
            ),
            (
                id: "\(prefix).decoder.vt-h264-\(scidHex)",
                kind: .videoDecoderSession,
                label: "单会话 VideoToolbox 硬解上下文 (\(scidHex))"
            )
        ]
    }

    public func exclusiveResourceSpecs() -> [AndroidExclusiveResourceSpec] {
        let owner = self.session
        let hook = self.customResourceReleaseHook
        let decoderRef = self.decoder
        return Self.standardResourceIDs(for: owner, scidHex: scidHex).map { item in
            AndroidExclusiveResourceSpec(
                resourceID: item.id,
                kind: item.kind,
                label: item.label,
                onRelease: {
                    if item.kind == .videoDecoderSession {
                        decoderRef.invalidate()
                    }
                    hook?(item.id, item.kind, owner)
                }
            )
        }
    }

    public func start(
        onFrameDecoded: @escaping @Sendable (PresentedFrame, String?) -> Void,
        onStreamInterrupted: @escaping @Sendable (String) -> Void
    ) throws {
        stateLock.withLock { state in
            state.isStarted = true
            state.isStopped = false
            state.onFrameDecoded = onFrameDecoded
            state.onStreamInterrupted = onStreamInterrupted
        }

        let lock = self.stateLock
        let slot = self.transportSlot
        slot.setOnFrameAvailable { [weak slot] snapshot in
            guard let slot, let frame = slot.readLatest(), frame.snapshot.frameID == snapshot.frameID else {
                return
            }
            let action: (PresentedFrame, String?, (@Sendable (PresentedFrame, String?) -> Void)?) = lock.withLock { st in
                if let expectedSize = st.expectedStreamSize, frame.snapshot.sourceSize != expectedSize {
                    return (frame, nil, nil)
                }
                st.lastDecodedFrame = frame
                guard st.isStarted, !st.isStopped else {
                    return (frame, st.activeFrameTag, nil)
                }
                return (frame, st.activeFrameTag, st.onFrameDecoded)
            }
            action.2?(action.0, action.1)
        }
    }

    public func stop() {
        stateLock.withLock { state in
            state.isStopped = true
        }
        transportSlot.setOnFrameAvailable(nil)
    }

    /// 向本传输注入一段 `scrcpy 5.0.1` 协议字节流，并同步等待该段内编码单元完成硬件解码。
    /// - Parameters:
    ///   - chunk: 符合 `scrcpy 5.0.1` 协议的视频流数据（首部、配置包、关键帧、旋转 `sessionSizeChanged` 包等）。
    ///   - frameTag: 可选脱敏帧标记，随解码输出帧一路保留至主线程视图提交记录。
    ///   - deliverToReceiver: 为 `false` 时仅解码并缓存该帧而不立即回调上层，便于构造已解码在途迟到回调样本。
    @discardableResult
    public func feedScrcpyStreamChunkSynchronously(
        _ chunk: Data,
        frameTag: String? = nil,
        deliverToReceiver: Bool = true
    ) throws -> PresentedFrame? {
        try ioQueue.sync {
            let previousDelivery = stateLock.withLock { st -> (@Sendable (PresentedFrame, String?) -> Void)? in
                st.activeFrameTag = frameTag
                if !deliverToReceiver {
                    let saved = st.onFrameDecoded
                    st.onFrameDecoded = nil
                    return saved
                }
                return nil
            }
            defer {
                if !deliverToReceiver {
                    stateLock.withLock { st in
                        if st.onFrameDecoded == nil {
                            st.onFrameDecoded = previousDelivery
                        }
                    }
                }
            }

            let events = try demuxer.feed(chunk)
            for event in events {
                switch event {
                case .header(let header):
                    stateLock.withLock { st in
                        st.expectedStreamSize = header.initialSize
                    }
                case .sessionSizeChanged(let newSize, _):
                    stateLock.withLock { st in
                        st.expectedStreamSize = newSize
                    }
                    decoder.markStreamInterrupted()
                case .unit(let unit):
                    decoder.decodeSynchronously(unit, for: session)
                }
            }
            return stateLock.withLock { $0.lastDecodedFrame }
        }
    }

    /// 构造一个模拟“断线前已在解码回调链路上排队、绕过了传输层开关”的延迟帧回调闭包（PM 风险 3 专项验证）。
    public func makeQueuedLateCallback(
        for frame: PresentedFrame,
        frameTag: String?
    ) -> (@Sendable () -> Void)? {
        let callback = stateLock.withLock { $0.onFrameDecoded }
        guard let callback else { return nil }
        return {
            callback(frame, frameTag)
        }
    }
}

/// 原生客户端 Android USB 投屏协调器（运行于 `@MainActor`，统筹发现分流、会话代次、主线程视图绑定与资源归属释放）。
///
/// 严格覆盖 FLY-005 全部契约：
/// - **AC-01**：解析或注入 `adb track-devices -l` / USB 设备样本，按硬件身份稳定绑定设备记录与授权状态；
///   未授权设备（`unauthorized`）全程阻断，既不启动视频会话也不短暂进入 `.starting` / `.casting`；
/// - **AC-02**：已授权设备启动会话并将首帧在主线程提交至该设备绑定的 `NativeVideoSurfaceView`；
/// - **AC-03**：流中旋转（`scrcpy 5.0.1` `sessionSizeChanged` 竖横屏分辨率切换或方向变化）后实时更新视图有效内容显示区域宽高比；
/// - **AC-04**：USB 断线立即使旧代次失效并释放旧会话独占资源；重连递增新代次，旧会话在新首帧前、后的迟到帧均在最终提交前被拦截；
/// - **AC-05**：退出投屏先停止接收该代次回调，再按归属仅释放本会话独占资源，完整保留共享资源与其他活跃会话资源。
@MainActor
public final class AndroidUsbCastingCoordinator {
    public typealias TransportFactory = @Sendable (UUID, String, SessionKey, String) -> any AndroidUsbStreamTransport

    public let registry: DeviceRegistry
    public let resourceTracker: AndroidUsbResourceTracker
    public let timeline: EventTimeline
    public let clock: any MonotonicClock

    public private(set) var discoveredDevices: [AndroidUsbDiscoveredDevice] = []
    public private(set) var stateTransitions: [AndroidUsbStateTransition] = []
    public private(set) var sessionLaunchRecords: [AndroidUsbSessionLaunchRecord] = []

    private var deviceSessions: [UUID: DeviceSession] = [:]
    private var nativeViews: [UUID: NativeVideoSurfaceView] = [:]
    private var activeTransports: [UUID: any AndroidUsbStreamTransport] = [:]
    /// 单设备已失效的最大会话代次水位线（断线或退出时立即同步推进，早于异步队列回调）。
    private var invalidatedGenerationByDevice: [UUID: UInt64] = [:]
    private var deviceTagOverrides: [DeviceIdentityToken: String] = [:]
    private var trackDemuxer = AdbTrackDevicesDemuxer()
    private let transportFactory: TransportFactory
    private let metalDevice: MTLDevice?

    private enum StartAbortReason {
        case unauthorized
        case unavailable(String)
        case stopped
    }

    private struct InFlightStartState {
        let requestID: UUID
        var waiters: [CheckedContinuation<Result<AndroidUsbStartOutcome, Error>, Never>] = []
    }

    private struct QueuedDiscoverySnapshot {
        let snapshotSequence: UInt64
        let trackedDevices: [AdbTrackedDevice]
        let autoStartAuthorized: Bool
        let continuation: CheckedContinuation<[AndroidUsbDiscoveredDevice], Never>?
    }

    /// 按设备隔离的单飞行启动请求表（F-005 / F-022 / F-024）：防并发重入，并在撤权、拔线或退出时同步作废。
    private var inFlightStartRequests: [UUID: InFlightStartState] = [:]
    private var cancelledStartReasonsByRequestID: [UUID: StartAbortReason] = [:]

    /// 按接收顺序串行应用发现快照的 FIFO 队列（F-019 / F-044）：协议流（支持单块多帧原子批量入队）、文本与直接注入共用同一队列。
    private var discoverySnapshotQueue: [QueuedDiscoverySnapshot] = []
    private var isDrainingDiscoveryQueue: Bool = false
    /// 发现快照与直接断线事件的统一单调递增序号（F-056）：防止断线前已出队挂起的旧授权快照在恢复后回写覆盖断线离线态。
    private var nextDiscoveryEventSequence: UInt64 = 1
    // 撤权事件序号同时作为设备授权 epoch。重复授权不改变 epoch。
    private var authorizationEpoch: [UUID: UInt64] = [:]
    private var latestReceived: UInt64 = 0
    private var lastApplied: UInt64 = 0
    private var discoveryPending: Bool { latestReceived != lastApplied }
    /// 离线测试在整批入队后放行旧注册，不依赖任务调度顺序。
    var onDiscoveryBatchEnqueued: (@MainActor () -> Void)?

    /// 仅供离线并发交错回归在设备注册前注入确定性挂起屏障；生产环境保持 nil。
    public var onBeforeDeviceRegistration: (@MainActor @Sendable (DeviceIdentityToken) async -> Void)? = nil
    /// 仅供离线并发交错回归在启动请求首次挂起处注入确定性屏障；生产环境保持 nil。
    public var onBeforeStartSessionPreparation: (@MainActor @Sendable (UUID) async -> Void)? = nil

    private var nextTransitionSeq: UInt64 = 1
    private var nextLaunchSeq: UInt64 = 1
    private var nextDeterministicScidCounter: UInt32 = 0x1005_0001

    public init(
        registry: DeviceRegistry = DeviceRegistry(mainDisplayName: "主屏幕"),
        resourceTracker: AndroidUsbResourceTracker? = nil,
        timeline: EventTimeline? = nil,
        clock: any MonotonicClock = SystemMonotonicClock(),
        metalDevice: MTLDevice? = MTLCreateSystemDefaultDevice(),
        transportFactory: TransportFactory? = nil
    ) {
        self.registry = registry
        self.clock = clock
        self.timeline = timeline ?? EventTimeline(clock: clock)
        self.resourceTracker = resourceTracker ?? AndroidUsbResourceTracker(registerDefaultSharedResources: true, clock: clock)
        self.metalDevice = metalDevice
        if let transportFactory {
            self.transportFactory = transportFactory
        } else {
            self.transportFactory = { deviceID, _, session, scidHex in
                ReplayScrcpyUsbStreamTransport(
                    deviceID: deviceID,
                    session: session,
                    scidHex: scidHex,
                    clock: clock
                )
            }
        }
    }

    /// 为指定设备标识预设脱敏测试标签（如 `"USB-UNAUTH-A"` / `"USB-AUTH-B"`），避免日志暴露原始序列号。
    public func setDeviceTag(_ tag: String, for identity: DeviceIdentityToken) {
        deviceTagOverrides[identity] = tag
    }

    public func deviceEntry(for deviceID: UUID) -> AndroidUsbDiscoveredDevice? {
        discoveredDevices.first { $0.deviceID == deviceID }
    }

    public func deviceSession(for deviceID: UUID) -> DeviceSession? {
        deviceSessions[deviceID]
    }

    public func activeTransport(for deviceID: UUID) -> (any AndroidUsbStreamTransport)? {
        activeTransports[deviceID]
    }

    /// 获取或创建与指定 `deviceID` 一一绑定的原生视频视图（`NativeVideoSurfaceView`）。
    @discardableResult
    public func nativeView(
        for deviceID: UUID,
        viewportSize: CGSize? = nil
    ) -> NativeVideoSurfaceView {
        if let existing = nativeViews[deviceID] {
            if let viewportSize, existing.currentSurfaceViewport().boundsSize != viewportSize {
                existing.setViewportSize(viewportSize)
            }
            return existing
        }
        let resolvedSize = viewportSize ?? CGSize(width: 360, height: 640)
        let expectedSession = deviceEntry(for: deviceID)?.activeSession
        let view = NativeVideoSurfaceView(
            windowID: "window.device.\(deviceID.uuidString)",
            deviceID: deviceID,
            initialExpectedSession: expectedSession,
            viewportSize: resolvedSize,
            metalDevice: metalDevice,
            clock: clock
        )
        if let invalidated = invalidatedGenerationByDevice[deviceID] {
            view.invalidateSessionGeneration(upToAndIncluding: invalidated)
        }
        nativeViews[deviceID] = view
        return view
    }

    /// 显式绑定外部创建的原生视频视图（强制校验视图 `boundDeviceID == deviceID`）。
    @discardableResult
    public func bindNativeView(_ view: NativeVideoSurfaceView, for deviceID: UUID) -> Bool {
        guard view.boundDeviceID == deviceID else {
            return false
        }
        if let invalidated = invalidatedGenerationByDevice[deviceID] {
            view.invalidateSessionGeneration(upToAndIncluding: invalidated)
        }
        if let active = deviceEntry(for: deviceID)?.activeSession {
            view.bindToSession(active)
        }
        nativeViews[deviceID] = view
        return true
    }

    // MARK: - 1. USB 设备发现与授权状态绑定（AC-01 / PM ① ② / F-019 / F-023）

    /// 注入原始 `adb host:track-devices-l` 协议帧字节流（4 字节十六进制长度前缀 + 设备列表负载）。
    /// 单块粘包解出多帧快照时在首个挂起点前一次性按序批量入队（F-044），杜绝同块提前自动启动与并发撤权顺序倒置。
    @discardableResult
    public func ingestAdbTrackDevicesWireChunk(
        _ chunk: Data,
        autoStartAuthorized: Bool = false
    ) async throws -> [AndroidUsbDiscoveredDevice] {
        // 验证共享 USB 跟踪资源处于可用状态。
        _ = try resourceTracker.useResource(id: AndroidUsbResourceTracker.defaultSharedUsbTrackerID)
        let snapshots = try trackDemuxer.feed(chunk)
        guard !snapshots.isEmpty else {
            return discoveredDevices
        }
        return await enqueueAndApplyDiscoverySnapshots(snapshots, autoStartAuthorized: autoStartAuthorized)
    }

    /// 注入 `adb devices -l` 文本输出样本。
    @discardableResult
    public func ingestAdbDeviceListOutput(
        _ output: String,
        autoStartAuthorized: Bool = false
    ) async -> [AndroidUsbDiscoveredDevice] {
        let body = output
            .split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("List of devices") }
            .joined(separator: "\n")
        let parsed = AdbTrackDevicesDemuxer.parseDeviceList(body)
        return await enqueueAndApplyDiscoverySnapshots([parsed], autoStartAuthorized: autoStartAuthorized)
    }

    /// 处理解析后的设备列表：与协议流、文本输出共用同一 FIFO 串行快照队列，严格按接收顺序应用完整快照（F-019）。
    @discardableResult
    public func ingestTrackedDevices(
        _ trackedDevices: [AdbTrackedDevice],
        autoStartAuthorized: Bool = false
    ) async -> [AndroidUsbDiscoveredDevice] {
        await enqueueAndApplyDiscoverySnapshots([trackedDevices], autoStartAuthorized: autoStartAuthorized)
    }

    private func nextEvent() -> UInt64 {
        defer { nextDiscoveryEventSequence += 1 }
        return nextDiscoveryEventSequence
    }

    // 只同步收紧授权。放行必须等注册完成，清理仍由串行消费者或直接断线入口负责。
    private func revoke(at index: Int, state: AdbDeviceState, sequence: UInt64) {
        let id = discoveredDevices[index].deviceID
        authorizationEpoch[id] = sequence
        discoveredDevices[index].adbState = state
        discoveredDevices[index].authorizationState = AndroidUsbAuthorizationState(adbState: state)
        cancelInFlightStart(for: id, reason: state == .unauthorized ? .unauthorized : .unavailable("USB 设备未就绪"))
    }

    private func receive(_ devices: [AdbTrackedDevice], sequence: UInt64) {
        latestReceived = sequence
        let states = Dictionary(devices.map { ($0.identity, $0.state) }, uniquingKeysWith: { _, last in last })
        for index in discoveredDevices.indices {
            guard let identity = discoveredDevices[index].record.verifiedIdentity else { continue }
            let state = states[identity] ?? .offline
            if state != .device { revoke(at: index, state: state, sequence: sequence) }
        }
    }

    private func enqueueAndApplyDiscoverySnapshots(
        _ snapshots: [[AdbTrackedDevice]],
        autoStartAuthorized: Bool
    ) async -> [AndroidUsbDiscoveredDevice] {
        guard !snapshots.isEmpty else {
            return discoveredDevices
        }
        return await withCheckedContinuation { continuation in
            let lastIndex = snapshots.count - 1
            for (index, trackedDevices) in snapshots.enumerated() {
                let seq = nextEvent()
                let usb = trackedDevices.filter { !$0.isWireless && $0.transportKind == .usb }
                receive(usb, sequence: seq)
                discoverySnapshotQueue.append(
                    QueuedDiscoverySnapshot(
                        snapshotSequence: seq,
                        trackedDevices: usb,
                        autoStartAuthorized: autoStartAuthorized,
                        continuation: index == lastIndex ? continuation : nil
                    )
                )
            }
            onDiscoveryBatchEnqueued?()
            drainDiscoveryQueueIfNeeded()
        }
    }

    private func drainDiscoveryQueueIfNeeded() {
        guard !isDrainingDiscoveryQueue else { return }
        isDrainingDiscoveryQueue = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            var pendingAutoStart = false
            var completedContinuations: [CheckedContinuation<[AndroidUsbDiscoveredDevice], Never>] = []

            while !self.discoverySnapshotQueue.isEmpty {
                let item = self.discoverySnapshotQueue.removeFirst()
                pendingAutoStart = pendingAutoStart || item.autoStartAuthorized
                await self.applyTrackedDevicesSnapshotSerially(
                    item.trackedDevices,
                    snapshotSequence: item.snapshotSequence
                )
                self.lastApplied = item.snapshotSequence
                if let cont = item.continuation {
                    completedContinuations.append(cont)
                }
            }

            // 允许新消费者立即处理撤权。旧候选列表只属于本轮已提交的快照。
            self.isDrainingDiscoveryQueue = false
            if pendingAutoStart {
                let round = self.lastApplied
                let candidateIDs = self.discoveredDevices
                    .filter { $0.authorizationState == .authorized && $0.castingPhase == .discovered }
                    .map(\.deviceID)
                for candidateID in candidateIDs {
                    guard self.latestReceived == round else { break }
                    _ = try? await self.startCasting(for: candidateID)
                }
            }

            let snapshotResult = self.discoveredDevices
            for cont in completedContinuations {
                cont.resume(returning: snapshotResult)
            }
        }
    }

    private func applyTrackedDevicesSnapshotSerially(
        _ trackedDevices: [AdbTrackedDevice],
        snapshotSequence: UInt64
    ) async {
        var presentIDs = Set<UUID>()

        for tracked in trackedDevices {
            if let hook = onBeforeDeviceRegistration {
                await hook(tracked.identity)
            }
            let candidate = DiscoveredDeviceCandidate(
                platform: .android,
                verifiedIdentity: tracked.identity,
                displayName: tracked.displayName,
                transport: .usb
            )
            let (record, _) = await registry.registerOrUpdate(candidate: candidate)
            presentIDs.insert(record.id)

            guard snapshotSequence >= authorizationEpoch[record.id, default: 0] else { continue }

            if deviceSessions[record.id] == nil {
                deviceSessions[record.id] = DeviceSession(
                    record: record,
                    isViewOnly: true,
                    bindingRequired: false,
                    authorizationPolicy: .explicitGrantRequired,
                    initialCapabilities: .viewOnly(reason: "Android USB 视频投屏会话"),
                    initialTier: .control,
                    clock: clock
                )
            }

            let tag = deviceTagOverrides[tracked.identity] ?? tracked.identity.redactedFingerprint
            let authState = AndroidUsbAuthorizationState(adbState: tracked.state)

            if let idx = discoveredDevices.firstIndex(where: { $0.deviceID == record.id }) {
                let previousPhase = discoveredDevices[idx].castingPhase
                discoveredDevices[idx].deviceTag = tag
                discoveredDevices[idx].record = record
                discoveredDevices[idx].adbState = tracked.state
                discoveredDevices[idx].authorizationState = authState

                switch authState {
                case .unauthorized:
                    // 同步作废该设备任何挂起中的启动请求（F-022）。
                    cancelInFlightStart(for: record.id, reason: .unauthorized)
                    if discoveredDevices[idx].activeSession != nil {
                        await teardownActiveSessionForDisconnectionOrRevocation(
                            deviceID: record.id,
                            targetPhase: .blockedUnauthorized,
                            reason: "USB 调试授权已撤销或未授权"
                        )
                    } else if previousPhase != .blockedUnauthorized {
                        transitionPhase(for: record.id, to: .blockedUnauthorized)
                    }

                case .unavailable(let rawState):
                    let reason = "USB 设备当前不可用（状态：\(rawState)）"
                    cancelInFlightStart(for: record.id, reason: .unavailable(reason))
                    if let lastActive = discoveredDevices[idx].activeSession {
                        await teardownActiveSessionForDisconnectionOrRevocation(
                            deviceID: record.id,
                            targetPhase: .disconnected(lastSession: lastActive, reason: reason),
                            reason: reason
                        )
                    } else {
                        let target = AndroidUsbCastingPhase.blockedUnavailable(reason: reason)
                        if previousPhase != target {
                            transitionPhase(for: record.id, to: target)
                        }
                    }

                case .authorized:
                    switch previousPhase {
                    case .blockedUnauthorized, .blockedUnavailable:
                        transitionPhase(for: record.id, to: .discovered)
                    default:
                        break
                    }
                }
            } else {
                let initialPhase: AndroidUsbCastingPhase
                switch authState {
                case .authorized:
                    initialPhase = .discovered
                case .unauthorized:
                    initialPhase = .blockedUnauthorized
                case .unavailable(let rawState):
                    initialPhase = .blockedUnavailable(reason: "USB 设备当前不可用（状态：\(rawState)）")
                }

                let entry = AndroidUsbDiscoveredDevice(
                    deviceID: record.id,
                    deviceTag: tag,
                    record: record,
                    adbState: tracked.state,
                    authorizationState: authState,
                    castingPhase: initialPhase
                )
                discoveredDevices.append(entry)
                recordTransition(
                    deviceID: record.id,
                    deviceTag: tag,
                    from: nil,
                    to: initialPhase,
                    authorizationState: authState
                )
            }
        }

        // 处理快照缺失设备（模拟物理拔线 · F-023）：
        // 无论此前是否有活动会话，均先同步将消失设备的连接与授权状态更新为离线并作废在途启动，
        // 杜绝拔线缺席设备在新快照重新上线授权前被再次启动进入 .casting。
        let missingDeviceIDs = discoveredDevices
            .map(\.deviceID)
            .filter { !presentIDs.contains($0) }

        for missingID in missingDeviceIDs {
            guard snapshotSequence >= authorizationEpoch[missingID, default: 0],
                  let idx = discoveredDevices.firstIndex(where: { $0.deviceID == missingID }) else { continue }
            let offlineReason = "USB 设备已从列表拔出"
            discoveredDevices[idx].adbState = .offline
            discoveredDevices[idx].authorizationState = .unavailable(.offline)
            cancelInFlightStart(for: missingID, reason: .unavailable(offlineReason))

            if let activeSession = discoveredDevices[idx].activeSession {
                await teardownActiveSessionForDisconnectionOrRevocation(
                    deviceID: missingID,
                    targetPhase: .disconnected(lastSession: activeSession, reason: offlineReason),
                    reason: offlineReason
                )
            } else {
                switch discoveredDevices[idx].castingPhase {
                case .disconnected, .stopped:
                    break
                default:
                    let target = AndroidUsbCastingPhase.blockedUnavailable(reason: "USB 设备已离线")
                    if discoveredDevices[idx].castingPhase != target {
                        transitionPhase(for: missingID, to: target)
                    }
                }
            }
        }
    }

    // MARK: - 2. 授权门禁、会话启动与资源归属登记（AC-01 / AC-02 / AC-05 / F-005 / F-022 / F-024）

    /// 启动指定 USB 设备的投屏会话。
    /// - 启动前严格检查 USB 授权状态；
    /// - 在进入首个 `await` 前登记单设备唯一在途启动请求（合并同设备并发启动，F-024）；
    /// - 挂起恢复后重新查找设备并复检请求有效性、最新授权状态与活跃会话（F-005 / F-022），未通过时零资源分配、零视图绑定、零进入 `.starting` / `.casting`。
    @discardableResult
    public func startCasting(for deviceID: UUID) async throws -> AndroidUsbStartOutcome {
        guard let initialIdx = discoveredDevices.firstIndex(where: { $0.deviceID == deviceID }) else {
            return .deviceNotFound(deviceID: deviceID)
        }

        // 1. 前置授权门禁（AC-01 / PM ② / 风险 1）。
        switch discoveredDevices[initialIdx].authorizationState {
        case .unauthorized:
            if discoveredDevices[initialIdx].castingPhase != .blockedUnauthorized {
                transitionPhase(for: deviceID, to: .blockedUnauthorized)
            }
            return .blockedUnauthorized(deviceID: deviceID)

        case .unavailable(let rawState):
            let reason = "USB 设备未就绪（\(rawState)）"
            let blockedPhase = AndroidUsbCastingPhase.blockedUnavailable(reason: reason)
            if discoveredDevices[initialIdx].castingPhase != blockedPhase {
                transitionPhase(for: deviceID, to: blockedPhase)
            }
            return .blockedUnavailable(deviceID: deviceID, reason: reason)

        case .authorized:
            break
        }

        guard !discoveryPending else {
            return .blockedUnavailable(deviceID: deviceID, reason: "正在更新 USB 授权")
        }
        let epoch = authorizationEpoch[deviceID, default: 0]
        if let active = discoveredDevices[initialIdx].activeSession {
            return .alreadyCasting(session: active)
        }
        if case .casting(let active) = discoveredDevices[initialIdx].castingPhase {
            return .alreadyCasting(session: active)
        }

        // 2. 同设备并发启动合并（F-005 / F-024）：若已有在途启动，直接复用该次启动结果，绝不并发分配相同 SessionKey 或覆盖传输。
        if inFlightStartRequests[deviceID] != nil {
            let joinedResult: Result<AndroidUsbStartOutcome, Error> = await withCheckedContinuation { cont in
                inFlightStartRequests[deviceID]?.waiters.append(cont)
            }
            return try joinedResult.get()
        }

        guard let sessionActor = deviceSessions[deviceID] else {
            return .deviceNotFound(deviceID: deviceID)
        }

        let requestID = UUID()
        inFlightStartRequests[deviceID] = InFlightStartState(requestID: requestID)

        var didCompleteInFlight = false
        func finishInFlight(_ result: Result<AndroidUsbStartOutcome, Error>) {
            guard !didCompleteInFlight else { return }
            didCompleteInFlight = true
            cancelledStartReasonsByRequestID.removeValue(forKey: requestID)
            if let current = self.inFlightStartRequests[deviceID], current.requestID == requestID {
                self.inFlightStartRequests.removeValue(forKey: deviceID)
                for waiter in current.waiters {
                    waiter.resume(returning: result)
                }
            }
        }

        do {
            if let hook = onBeforeStartSessionPreparation {
                await hook(deviceID)
            }

            // 3. 计算严格单调递增的会话代次（重连时必大于一切已失效的旧代次）。
            var sessionKey = await sessionActor.currentSessionKey()
            let minRequiredGen = (invalidatedGenerationByDevice[deviceID] ?? 0) &+ 1
            while sessionKey.generation < minRequiredGen {
                guard inFlightStartRequests[deviceID]?.requestID == requestID else { break }
                _ = await sessionActor.invalidateSessionAndBeginReconnect(
                    reason: "推进至重连新代次",
                    recoverable: true,
                    keepVideoFrozen: true
                )
                sessionKey = await sessionActor.currentSessionKey()
            }

            // 4. 全部 await 结束后重新定位设备并严格复检请求有效性、当前授权状态、活动会话与代次水位（F-005 / F-022 / F-024）。
            if inFlightStartRequests[deviceID]?.requestID != requestID {
                let abortReason = cancelledStartReasonsByRequestID.removeValue(forKey: requestID) ?? .stopped
                let abortedOutcome = outcomeForAbortReason(abortReason, deviceID: deviceID)
                finishInFlight(.success(abortedOutcome))
                return abortedOutcome
            }

            guard let idx = discoveredDevices.firstIndex(where: { $0.deviceID == deviceID }) else {
                let outcome = AndroidUsbStartOutcome.deviceNotFound(deviceID: deviceID)
                finishInFlight(.success(outcome))
                return outcome
            }

            switch discoveredDevices[idx].authorizationState {
            case .unauthorized:
                if discoveredDevices[idx].castingPhase != .blockedUnauthorized {
                    transitionPhase(for: deviceID, to: .blockedUnauthorized)
                }
                let outcome = AndroidUsbStartOutcome.blockedUnauthorized(deviceID: deviceID)
                finishInFlight(.success(outcome))
                return outcome

            case .unavailable(let rawState):
                let reason = "USB 设备未就绪（\(rawState)）"
                let blockedPhase = AndroidUsbCastingPhase.blockedUnavailable(reason: reason)
                if discoveredDevices[idx].castingPhase != blockedPhase {
                    transitionPhase(for: deviceID, to: blockedPhase)
                }
                let outcome = AndroidUsbStartOutcome.blockedUnavailable(deviceID: deviceID, reason: reason)
                finishInFlight(.success(outcome))
                return outcome

            case .authorized:
                break
            }

            guard !discoveryPending, epoch == authorizationEpoch[deviceID, default: 0] else {
                let outcome = AndroidUsbStartOutcome.blockedUnavailable(deviceID: deviceID, reason: "USB 授权已变化")
                finishInFlight(.success(outcome))
                return outcome
            }

            if let existingActive = discoveredDevices[idx].activeSession {
                let outcome = AndroidUsbStartOutcome.alreadyCasting(session: existingActive)
                finishInFlight(.success(outcome))
                return outcome
            }

            let latestInvalidated = invalidatedGenerationByDevice[deviceID] ?? 0
            guard sessionKey.generation > latestInvalidated else {
                let reason = "启动期间会话代次已失效（#\(sessionKey.generation) <= #\(latestInvalidated)）"
                let outcome = AndroidUsbStartOutcome.blockedUnavailable(deviceID: deviceID, reason: reason)
                finishInFlight(.success(outcome))
                return outcome
            }

            // 以下阶段在 @MainActor 同步无挂起原子执行（零 await）：切 .starting → 登记资源 → 绑定视图 → 启动传输 → 切 .casting。
            let scidVal = nextDeterministicScidCounter
            nextDeterministicScidCounter &+= 1
            let scidHex = String(format: "%08x", scidVal & 0x7FFF_FFFF)

            transitionPhase(for: deviceID, to: .starting(session: sessionKey))

            let sharedIDs = [
                AndroidUsbResourceTracker.defaultSharedAdbServerID,
                AndroidUsbResourceTracker.defaultSharedUsbTrackerID,
                AndroidUsbResourceTracker.defaultSharedMetalDeviceID
            ]
            for sharedID in sharedIDs {
                try resourceTracker.borrowSharedResource(id: sharedID, by: sessionKey)
            }

            let tag = discoveredDevices[idx].deviceTag
            let transport = transportFactory(deviceID, tag, sessionKey, scidHex)
            let exclusiveSpecs = transport.exclusiveResourceSpecs()

            do {
                for spec in exclusiveSpecs {
                    try resourceTracker.acquireExclusiveResource(
                        id: spec.resourceID,
                        kind: spec.kind,
                        label: spec.label,
                        owner: sessionKey,
                        onRelease: spec.onRelease
                    )
                }

                let view = nativeView(for: deviceID)
                view.bindToSession(sessionKey, clearDisplayedFrame: true)

                let originDeviceID = deviceID
                let originSession = sessionKey
                try transport.start(
                    onFrameDecoded: { [weak self] decodedFrame, frameTag in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            _ = await self.handleTransportFrameCallback(
                                decodedFrame,
                                originDeviceID: originDeviceID,
                                originSession: originSession,
                                frameTag: frameTag
                            )
                        }
                    },
                    onStreamInterrupted: { [weak self] reason in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            guard self.deviceEntry(for: originDeviceID)?.activeSession == originSession else {
                                return
                            }
                            await self.handleUsbDisconnected(for: originDeviceID, reason: reason)
                        }
                    }
                )
            } catch {
                // 启动异常回滚：仅释放本代次已申请的独占资源，保留共享资源与其他会话。
                transport.stop()
                _ = resourceTracker.releaseResourcesOwned(by: sessionKey)
                invalidatedGenerationByDevice[deviceID] = max(invalidatedGenerationByDevice[deviceID] ?? 0, sessionKey.generation)
                nativeViews[deviceID]?.invalidateSessionGeneration(upToAndIncluding: sessionKey.generation)
                transitionPhase(
                    for: deviceID,
                    to: .disconnected(lastSession: sessionKey, reason: "启动 USB 投屏失败：\(error)")
                )
                throw error
            }

            activeTransports[deviceID] = transport
            if let commitIdx = discoveredDevices.firstIndex(where: { $0.deviceID == deviceID }) {
                discoveredDevices[commitIdx].activeSession = sessionKey
                discoveredDevices[commitIdx].activeScidHex = scidHex
            }
            transitionPhase(for: deviceID, to: .casting(session: sessionKey))

            let launchSeq = nextLaunchSeq
            nextLaunchSeq &+= 1
            sessionLaunchRecords.append(
                AndroidUsbSessionLaunchRecord(
                    sequence: launchSeq,
                    deviceID: deviceID,
                    deviceTag: tag,
                    session: sessionKey,
                    scidHex: scidHex,
                    ownedResourceIDs: resourceTracker.ownedResourceIDs(for: sessionKey),
                    borrowedSharedResourceIDs: resourceTracker.borrowedSharedResourceIDs(for: sessionKey),
                    timestampNanoseconds: clock.nowNanoseconds()
                )
            )

            timeline.record(
                deviceID: deviceID,
                sessionGeneration: sessionKey.generation,
                category: "AndroidUsbCasting",
                level: .info,
                message: "已启动 USB 投屏会话 gen=#\(sessionKey.generation) scid=\(scidHex)"
            )
            let outcome = AndroidUsbStartOutcome.started(session: sessionKey, scidHex: scidHex)
            finishInFlight(.success(outcome))
            return outcome
        } catch {
            finishInFlight(.failure(error))
            throw error
        }
    }

    // MARK: - 3. 主线程帧接收与最终绑定核对（AC-02 / AC-03 / AC-04 / F-006 / F-022）

    /// 供传输回调与受控重连迟到回调测试调用的主线程帧提交入口。
    /// 协调器门禁（代次水位、设备存在、已授权、匹配当前活跃会话）采用 fail-closed 策略：
    /// 任一校验失败均仅记录拒绝审计并硬性返回 `false`，绝不把未授权或非活跃会话帧交给视图正常提交。
    @discardableResult
    public func handleTransportFrameCallback(
        _ frame: PresentedFrame,
        originDeviceID: UUID,
        originSession: SessionKey,
        frameTag: String? = nil
    ) async -> Bool {
        let view = nativeView(for: originDeviceID)

        if let invalidated = invalidatedGenerationByDevice[originDeviceID],
           originSession.generation <= invalidated {
            view.invalidateSessionGeneration(upToAndIncluding: invalidated)
            view.recordRejectedSubmission(
                frame,
                originDeviceID: originDeviceID,
                originSession: originSession,
                frameTag: frameTag,
                reason: .staleSessionGeneration(
                    minimumAccepted: invalidated &+ 1,
                    actual: originSession.generation
                )
            )
            return false
        }

        guard let idx = discoveredDevices.firstIndex(where: { $0.deviceID == originDeviceID }) else {
            view.recordRejectedSubmission(
                frame,
                originDeviceID: originDeviceID,
                originSession: originSession,
                frameTag: frameTag,
                reason: .coordinatorRejected(reason: "未登记的 USB 设备")
            )
            return false
        }

        guard discoveredDevices[idx].authorizationState == .authorized else {
            view.invalidateSessionGeneration(
                upToAndIncluding: originSession.generation,
                freezeLastFrame: false,
                clearDisplayedFrame: true
            )
            view.recordRejectedSubmission(
                frame,
                originDeviceID: originDeviceID,
                originSession: originSession,
                frameTag: frameTag,
                reason: .coordinatorRejected(reason: "USB 设备未授权或已离线")
            )
            return false
        }

        guard let activeSession = discoveredDevices[idx].activeSession,
              activeSession == originSession else {
            let reason: DroppedVideoSubmissionReason
            if let active = discoveredDevices[idx].activeSession {
                reason = .unexpectedSession(expected: active, actual: originSession)
            } else {
                reason = .coordinatorRejected(reason: "设备当前无活跃投屏会话")
            }
            view.recordRejectedSubmission(
                frame,
                originDeviceID: originDeviceID,
                originSession: originSession,
                frameTag: frameTag,
                reason: reason
            )
            return false
        }

        // 协调器门禁通过后，再在主线程视图做最终绑定与代次核对并完成布局内容区域与按需重绘更新。
        let committed = view.submitFrameOnMainThread(
            frame,
            originDeviceID: originDeviceID,
            originSession: originSession,
            frameTag: frameTag
        )
        guard committed else {
            return false
        }

        if let latestIdx = discoveredDevices.firstIndex(where: { $0.deviceID == originDeviceID }) {
            discoveredDevices[latestIdx].latestDisplaySize = frame.snapshot.displayContentPixelSize
        }

        if let sessionActor = deviceSessions[originDeviceID] {
            _ = await sessionActor.acceptFrameMetadata(
                session: originSession,
                frameID: frame.snapshot.frameID,
                sourceSize: frame.snapshot.sourceSize,
                orientation: frame.snapshot.orientation,
                activeCrop: frame.snapshot.activeCrop,
                receivedAtNanoseconds: frame.snapshot.receivedAtNanoseconds
            )
        }
        return true
    }

    // MARK: - 4. USB 断线失效、重连新代次与退出资源释放（AC-04 / AC-05 / F-022 / F-023）

    /// 处理实际 USB 断线：同步分配断线序号、将设备置为离线、作废在途启动请求、使旧代次失效并释放旧代次独占资源（F-023 / F-056）。
    public func handleUsbDisconnected(
        for deviceID: UUID,
        reason: String = "USB 连接已断开"
    ) async {
        guard let idx = discoveredDevices.firstIndex(where: { $0.deviceID == deviceID }) else {
            return
        }
        revoke(at: idx, state: .offline, sequence: nextEvent())

        let oldSession = discoveredDevices[idx].activeSession
        await teardownActiveSessionForDisconnectionOrRevocation(
            deviceID: deviceID,
            targetPhase: .disconnected(lastSession: oldSession, reason: reason),
            reason: reason
        )
    }

    /// USB 恢复连接并重新授权后重建投屏：
    /// - 若设备仍处于拔线离线或未授权状态，严格阻断重启（F-023）；
    /// - 若设备当前在线且已授权，先主动清理既有活动会话（保留在线授权态），再在同一 `deviceID` 上创建全新会话代次。
    @discardableResult
    public func reconnectCasting(for deviceID: UUID) async throws -> AndroidUsbStartOutcome {
        guard let idx = discoveredDevices.firstIndex(where: { $0.deviceID == deviceID }) else {
            return .deviceNotFound(deviceID: deviceID)
        }
        switch discoveredDevices[idx].authorizationState {
        case .unauthorized:
            if discoveredDevices[idx].castingPhase != .blockedUnauthorized {
                transitionPhase(for: deviceID, to: .blockedUnauthorized)
            }
            return .blockedUnauthorized(deviceID: deviceID)
        case .unavailable(let rawState):
            return .blockedUnavailable(deviceID: deviceID, reason: "USB 设备未就绪（\(rawState)）")
        case .authorized:
            break
        }

        guard !discoveryPending else {
            return .blockedUnavailable(deviceID: deviceID, reason: "正在更新 USB 授权")
        }
        let epoch = authorizationEpoch[deviceID, default: 0]
        if let oldSession = discoveredDevices[idx].activeSession {
            await teardownActiveSessionForDisconnectionOrRevocation(
                deviceID: deviceID,
                targetPhase: .disconnected(lastSession: oldSession, reason: "重连前清理旧会话"),
                reason: "重连前清理旧会话"
            )
        }
        guard !discoveryPending, epoch == authorizationEpoch[deviceID, default: 0] else {
            return .blockedUnavailable(deviceID: deviceID, reason: "USB 授权已变化")
        }
        return try await startCasting(for: deviceID)
    }

    /// 退出目标设备的 USB 投屏：
    /// 1. 同步作废在途启动请求，先停止接收该代次传输回调并使该代次在视图与协调器同步失效；
    /// 2. 按归属释放该会话独占拥有的全部资源，解除对共享资源的借用引用；
    /// 3. 保留全部共享资源及其他会话的资源与正常投屏状态。
    @discardableResult
    public func stopCasting(for deviceID: UUID) async -> [AndroidResourceReleaseCall] {
        guard let idx = discoveredDevices.firstIndex(where: { $0.deviceID == deviceID }) else {
            return []
        }

        cancelInFlightStart(for: deviceID, reason: .stopped)
        let exitingSession = discoveredDevices[idx].activeSession
        let transport = activeTransports.removeValue(forKey: deviceID)

        // 1. 先停止回调并同步推进失效代次水位线。
        transport?.stop()
        if let exitingSession {
            invalidatedGenerationByDevice[deviceID] = max(
                invalidatedGenerationByDevice[deviceID] ?? 0,
                exitingSession.generation
            )
            nativeViews[deviceID]?.invalidateSessionGeneration(
                upToAndIncluding: exitingSession.generation,
                freezeLastFrame: false,
                clearDisplayedFrame: true
            )
        }

        discoveredDevices[idx].activeSession = nil
        discoveredDevices[idx].activeScidHex = nil

        // 2. 按会话代次归属精确释放独占资源（共享资源仅解借用，绝不释放）。
        let released: [AndroidResourceReleaseCall]
        if let exitingSession {
            released = resourceTracker.releaseResourcesOwned(by: exitingSession)
        } else {
            released = []
        }

        if let sessionActor = deviceSessions[deviceID] {
            await sessionActor.disconnect(reason: "已退出 Android USB 投屏")
        }

        transitionPhase(for: deviceID, to: .stopped(lastSession: exitingSession))
        timeline.record(
            deviceID: deviceID,
            sessionGeneration: exitingSession?.generation,
            category: "AndroidUsbCasting",
            level: .info,
            message: "已退出 USB 投屏并释放本会话 \(released.count) 项独占资源"
        )
        return released
    }

    // MARK: - 内部状态转换与断线清理辅助

    private func cancelInFlightStart(for deviceID: UUID, reason: StartAbortReason) {
        guard let cancelled = inFlightStartRequests.removeValue(forKey: deviceID) else {
            return
        }
        cancelledStartReasonsByRequestID[cancelled.requestID] = reason
        let outcome = outcomeForAbortReason(reason, deviceID: deviceID)
        for waiter in cancelled.waiters {
            waiter.resume(returning: .success(outcome))
        }
    }

    private func outcomeForAbortReason(_ reason: StartAbortReason, deviceID: UUID) -> AndroidUsbStartOutcome {
        switch reason {
        case .unauthorized:
            return .blockedUnauthorized(deviceID: deviceID)
        case .unavailable(let detail):
            return .blockedUnavailable(deviceID: deviceID, reason: detail)
        case .stopped:
            return .blockedUnavailable(deviceID: deviceID, reason: "启动请求已被主动取消或退出")
        }
    }

    private func teardownActiveSessionForDisconnectionOrRevocation(
        deviceID: UUID,
        targetPhase: AndroidUsbCastingPhase,
        reason: String
    ) async {
        guard let idx = discoveredDevices.firstIndex(where: { $0.deviceID == deviceID }) else {
            return
        }
        let oldSession = discoveredDevices[idx].activeSession
        let transport = activeTransports.removeValue(forKey: deviceID)

        // 1. 先停止旧传输回调，同步失效旧代次并通知绑定视图拦截一切旧代次在途帧。
        transport?.stop()
        if let oldSession {
            invalidatedGenerationByDevice[deviceID] = max(
                invalidatedGenerationByDevice[deviceID] ?? 0,
                oldSession.generation
            )
            let shouldClearFrame = (targetPhase == .blockedUnauthorized)
            nativeViews[deviceID]?.invalidateSessionGeneration(
                upToAndIncluding: oldSession.generation,
                freezeLastFrame: !shouldClearFrame,
                clearDisplayedFrame: shouldClearFrame
            )
        }

        discoveredDevices[idx].activeSession = nil
        discoveredDevices[idx].activeScidHex = nil

        // 2. 释放旧代次独占资源，保留共享资源与其他会话。
        if let oldSession {
            _ = resourceTracker.releaseResourcesOwned(by: oldSession)
        }

        // 在挂起前提交阶段，防止旧清理恢复后覆盖更新的发现结果。
        transitionPhase(for: deviceID, to: targetPhase)

        // 3. 推进 DeviceSession 代次并冻结等待重连。
        if let sessionActor = deviceSessions[deviceID] {
            let currentKey = await sessionActor.currentSessionKey()
            if oldSession == nil || currentKey.generation <= (oldSession?.generation ?? 0) {
                _ = await sessionActor.invalidateSessionAndBeginReconnect(
                    reason: reason,
                    recoverable: true,
                    keepVideoFrozen: true
                )
            }
        }
    }

    private func transitionPhase(for deviceID: UUID, to nextPhase: AndroidUsbCastingPhase) {
        guard let index = discoveredDevices.firstIndex(where: { $0.deviceID == deviceID }) else { return }
        let prev = discoveredDevices[index].castingPhase
        guard prev != nextPhase else { return }
        discoveredDevices[index].castingPhase = nextPhase
        recordTransition(
            deviceID: discoveredDevices[index].deviceID,
            deviceTag: discoveredDevices[index].deviceTag,
            from: prev,
            to: nextPhase,
            authorizationState: discoveredDevices[index].authorizationState
        )
    }

    private func recordTransition(
        deviceID: UUID,
        deviceTag: String,
        from: AndroidUsbCastingPhase?,
        to: AndroidUsbCastingPhase,
        authorizationState: AndroidUsbAuthorizationState
    ) {
        let seq = nextTransitionSeq
        nextTransitionSeq &+= 1
        stateTransitions.append(
            AndroidUsbStateTransition(
                sequence: seq,
                deviceID: deviceID,
                deviceTag: deviceTag,
                fromPhase: from,
                toPhase: to,
                authorizationState: authorizationState,
                timestampNanoseconds: clock.nowNanoseconds()
            )
        )
    }
}

// MARK: - 脱敏离线样本构造器（ADB track-devices 帧与带四象限方向标记的 scrcpy 5.0.1 H.264 视频流）

/// 四象限高对比方向色块定义（用于离屏核验设备归属、方向旋转与旧尺寸/旧帧残留 · PM 风险 2 / 3）。
public struct DirectionalQuadrantPalette: Sendable, Equatable {
    public let topLeft: OffscreenRGBAColor
    public let topRight: OffscreenRGBAColor
    public let bottomLeft: OffscreenRGBAColor
    public let bottomRight: OffscreenRGBAColor

    public init(
        topLeft: OffscreenRGBAColor,
        topRight: OffscreenRGBAColor,
        bottomLeft: OffscreenRGBAColor,
        bottomRight: OffscreenRGBAColor
    ) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomLeft = bottomLeft
        self.bottomRight = bottomRight
    }
}

/// 离线回放协议样本生成工具（零真机依赖，严格输出标准 `adb track-devices -l` 与 `scrcpy 5.0.1` 字节流）。
public enum AndroidOfflineScrcpySampleBuilder {
    /// 构造标准 4 字节十六进制长度前缀的 `adb host:track-devices-l` 协议包。
    public static func makeAdbTrackDevicesPacket(lines: [String]) -> Data {
        let payload = lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
        let utf8 = Data(payload.utf8)
        let header = String(format: "%04x", utf8.count)
        return Data(header.utf8) + utf8
    }

    /// 构造 `scrcpy 5.0.1` 64 字节设备名 + 4 字节编码类型 + 12 字节初始会话尺寸头。
    public static func makeScrcpyStreamHeader(
        deviceName: String,
        codec: UInt32 = ScrcpyProtocol.codecIDH264,
        size: PixelSize
    ) -> Data {
        var data = Data()
        var nameBytes = Array(deviceName.utf8.prefix(ScrcpyProtocol.deviceNameHeaderLength))
        if nameBytes.count < ScrcpyProtocol.deviceNameHeaderLength {
            nameBytes.append(contentsOf: repeatElement(0, count: ScrcpyProtocol.deviceNameHeaderLength - nameBytes.count))
        }
        data.append(contentsOf: nameBytes)
        var codecBE = codec.bigEndian
        withUnsafeBytes(of: &codecBE) { data.append(contentsOf: $0) }
        data.append(
            ScrcpyStreamDemuxer.encodeSessionPacket(
                width: UInt32(size.width),
                height: UInt32(size.height)
            )
        )
        return data
    }

    /// 生成带明确四象限方向色块的 `32BGRA` `CVPixelBuffer`。
    public static func makeQuadrantPixelBuffer(
        size: PixelSize,
        palette: DirectionalQuadrantPalette
    ) -> CVPixelBuffer? {
        guard size.isValid else { return nil }
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var pbOut: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            size.width,
            size.height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pbOut
        )
        guard status == kCVReturnSuccess, let pb = pbOut else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }

        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let midX = size.width / 2
        let midY = size.height / 2

        for y in 0..<size.height {
            let rowPtr = base.advanced(by: y * bytesPerRow)
            let isTop = (y < midY)
            for x in 0..<size.width {
                let isLeft = (x < midX)
                let color: OffscreenRGBAColor
                switch (isTop, isLeft) {
                case (true, true): color = palette.topLeft
                case (true, false): color = palette.topRight
                case (false, true): color = palette.bottomLeft
                case (false, false): color = palette.bottomRight
                }
                let offset = x * 4
                rowPtr[offset] = color.b
                rowPtr[offset + 1] = color.g
                rowPtr[offset + 2] = color.r
                rowPtr[offset + 3] = color.a
            }
        }
        return pb
    }

    /// 安全拷贝 `CMBlockBuffer` 全部字节并拆分 4 字节长度前缀 NAL 单元（兼容多段非连续内存块拼接的 `CMBlockBuffer` · F-027）。
    public static func extractLengthPrefixedNALUnits(from dataBuffer: CMBlockBuffer) -> [Data]? {
        let totalLength = CMBlockBufferGetDataLength(dataBuffer)
        guard totalLength > 0 else {
            return nil
        }
        var contiguousData = Data(count: totalLength)
        let copyStatus: OSStatus = contiguousData.withUnsafeMutableBytes { rawBuffer in
            guard let destination = rawBuffer.baseAddress else {
                return kCMBlockBufferBadPointerParameterErr
            }
            return CMBlockBufferCopyDataBytes(
                dataBuffer,
                atOffset: 0,
                dataLength: totalLength,
                destination: destination
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            return nil
        }
        return try? VideoBitstreamParser.splitLengthPrefixedNALUnits(contiguousData)
    }

    /// 使用本地 VideoToolbox 编码单帧四象限图案为 H.264 Annex B 配置包（SPS/PPS）与 IDR 关键帧负载。
    public static func encodeH264ConfigAndKeyframe(
        size: PixelSize,
        palette: DirectionalQuadrantPalette,
        ptsMicros: UInt64 = 16_666
    ) -> (configPacket: Data, keyframePacket: Data)? {
        guard let pixelBuffer = makeQuadrantPixelBuffer(size: size, palette: palette) else {
            return nil
        }

        var session: VTCompressionSession?
        guard VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(size.width),
            height: Int32(size.height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        ) == noErr, let session else {
            return nil
        }
        defer { VTCompressionSessionInvalidate(session) }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTCompressionSessionPrepareToEncodeFrames(session)

        let encodedLock = OSAllocatedUnfairLock<(Data, Data)?>(initialState: nil)
        let props: CFDictionary = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary

        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: CMTime(value: Int64(ptsMicros), timescale: 1_000_000),
            duration: .invalid,
            frameProperties: props,
            infoFlagsOut: nil
        ) { cbStatus, _, sampleBuffer in
            guard cbStatus == noErr, let sampleBuffer else { return }

            var paramNALs: [Data] = []
            if let desc = CMSampleBufferGetFormatDescription(sampleBuffer) {
                var count = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    desc,
                    parameterSetIndex: 0,
                    parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil,
                    parameterSetCountOut: &count,
                    nalUnitHeaderLengthOut: nil
                )
                for idx in 0..<count {
                    var ptr: UnsafePointer<UInt8>?
                    var len = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        desc,
                        parameterSetIndex: idx,
                        parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &len,
                        parameterSetCountOut: nil,
                        nalUnitHeaderLengthOut: nil
                    ) == noErr, let ptr, len > 0 {
                        paramNALs.append(Data(bytes: ptr, count: len))
                    }
                }
            }

            var sliceNALs: [Data] = []
            if let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer),
               let slices = extractLengthPrefixedNALUnits(from: dataBuffer) {
                sliceNALs = slices
            }

            guard !paramNALs.isEmpty, !sliceNALs.isEmpty else { return }
            let configAnnexB = VideoBitstreamParser.makeAnnexBData(from: paramNALs)
            let keyAnnexB = VideoBitstreamParser.makeAnnexBData(from: sliceNALs)
            let cfgPkt = ScrcpyStreamDemuxer.encodeMediaPacket(
                ptsMicros: 0,
                isConfig: true,
                isKeyframe: false,
                payload: configAnnexB
            )
            let keyPkt = ScrcpyStreamDemuxer.encodeMediaPacket(
                ptsMicros: ptsMicros,
                isConfig: false,
                isKeyframe: true,
                payload: keyAnnexB
            )
            encodedLock.withLock { $0 = (cfgPkt, keyPkt) }
        }
        guard status == noErr else { return nil }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        return encodedLock.withLock { $0 }
    }

    /// 构造完整的 `scrcpy 5.0.1` 首屏字节流（64B 设备名 + 4B h264 + 12B 初始尺寸包 + SPS/PPS 配置包 + 首帧 IDR 包）。
    public static func makeInitialScrcpyStreamChunk(
        deviceName: String,
        size: PixelSize,
        palette: DirectionalQuadrantPalette,
        ptsMicros: UInt64 = 16_666
    ) -> Data? {
        guard let (cfgPkt, keyPkt) = encodeH264ConfigAndKeyframe(
            size: size,
            palette: palette,
            ptsMicros: ptsMicros
        ) else {
            return nil
        }
        var stream = makeScrcpyStreamHeader(deviceName: deviceName, size: size)
        stream.append(cfgPkt)
        stream.append(keyPkt)
        return stream
    }

    /// 构造 `scrcpy 5.0.1` 流中旋转字节流（12B `sessionSizeChanged` 包 + 新分辨率 SPS/PPS 配置包 + 新分辨率 IDR 关键帧包）。
    public static func makeRotatedScrcpyStreamChunk(
        newSize: PixelSize,
        palette: DirectionalQuadrantPalette,
        ptsMicros: UInt64
    ) -> Data? {
        guard let (cfgPkt, keyPkt) = encodeH264ConfigAndKeyframe(
            size: newSize,
            palette: palette,
            ptsMicros: ptsMicros
        ) else {
            return nil
        }
        var stream = ScrcpyStreamDemuxer.encodeSessionPacket(
            width: UInt32(newSize.width),
            height: UInt32(newSize.height),
            clientResized: false
        )
        stream.append(cfgPkt)
        stream.append(keyPkt)
        return stream
    }
}
