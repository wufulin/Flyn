import Darwin
import DeviceCore
import Foundation
import Media
import os

public enum CoreDeviceDriverError: Error, Sendable, Equatable {
    case missingBridgeScript
    case missingBridgeRuntime(String)
    case socketSetupFailed(String)
    case bridgeRequestTimedOut(method: String)
    case bridgeRejected(method: String, code: String, message: String)
    case bindingRejected(BindingRejectionReason)
    case bridgeExitedUnexpectedly(Int32)
}

/// CoreDevice 桥接进程启动选项（不写死本机路径，支持测试注入假桥接命令）。
public struct CoreDeviceBridgeLaunchOptions: Sendable, Equatable {
    public let executablePath: String
    public let arguments: [String]
    public let environment: [String: String]
    public let requestTimeoutSeconds: Double
    public let displayID: Int

    public init(
        executablePath: String,
        arguments: [String],
        environment: [String: String] = [:],
        requestTimeoutSeconds: Double = 20.0,
        displayID: Int = 1
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.environment = environment
        self.requestTimeoutSeconds = max(1.0, requestTimeoutSeconds)
        self.displayID = displayID
    }

    /// 默认使用用户自行安装的 `uvx` + 固定版本 `pymobiledevice3==11.69.0`（ADR 0003）。
    public static func defaultUvxLaunch(
        requirement: ExternalBridgeToolRequirement = .pymobiledevice3Baseline,
        userUvxPath: String? = nil,
        requestTimeoutSeconds: Double = 20.0
    ) throws -> CoreDeviceBridgeLaunchOptions {
        guard let scriptURL = CoreDeviceDiscovery.bundledBridgeScriptURL() else {
            throw CoreDeviceDriverError.missingBridgeScript
        }
        guard let uvxPath = CoreDeviceDiscovery.resolveExecutable(named: "uvx", userOverridePath: userUvxPath) else {
            throw CoreDeviceDriverError.missingBridgeRuntime("未找到 uvx，请先安装 uv 并确保 pymobiledevice3==\(requirement.expectedVersion) 可用")
        }
        return CoreDeviceBridgeLaunchOptions(
            executablePath: uvxPath,
            arguments: [
                "--python", "3.12",
                "--from", "\(requirement.name)==\(requirement.expectedVersion)",
                "python", "-u", scriptURL.path
            ],
            environment: ["PYTHONUNBUFFERED": "1"],
            requestTimeoutSeconds: requestTimeoutSeconds
        )
    }
}

/// CoreDevice 控制载荷翻译器：将已通过权威内核校验的 `InputCommandPayload` 转为桥接 NDJSON 方法与参数。
public enum CoreDeviceControlTranslator {
    public static func translate(_ payload: InputCommandPayload) -> (method: String, parameters: [String: String])? {
        func formatCoord(_ value: Double) -> String {
            String(format: "%.6f", value)
        }

        switch payload.action {
        case .tap:
            guard let p = payload.protocolPoint else { return nil }
            return ("tap", ["u": formatCoord(p.u), "v": formatCoord(p.v), "holdMs": "50"])
        case .touchDown:
            guard let p = payload.protocolPoint else { return nil }
            return ("touch_down", ["u": formatCoord(p.u), "v": formatCoord(p.v)])
        case .touchMove:
            guard let p = payload.protocolPoint else { return nil }
            return ("touch_move", ["u": formatCoord(p.u), "v": formatCoord(p.v)])
        case .touchUp:
            guard let p = payload.protocolPoint else { return nil }
            return ("touch_up", ["u": formatCoord(p.u), "v": formatCoord(p.v)])
        case .touchCancel:
            // 注：Python 桥接侧对无坐标 `touch_cancel` 当前以 (0.5, 0.5) 抬起兜底，真实真机语义待真机实测确认后再收口。
            return ("touch_cancel", [:])
        case .hold(_, let durationMs):
            guard let p = payload.protocolPoint else { return nil }
            return ("hold", ["u": formatCoord(p.u), "v": formatCoord(p.v), "durationMs": "\(durationMs)"])
        case .home:
            return ("home", [:])
        case .back, .keyDown, .keyUp, .commitText:
            return nil
        }
    }
}

/// 不可重绑定的 CoreDevice 同步控制连接（ADR 0006）：
/// - 单次有效，`close()` 或任意写入失败后永久关闭不可重开，绝不对外暴露可写引用；
/// - 每次 `write(_:capability:)` 必须先通过 `capability.authorizeSingleWrite(on: self, payload: payload)` 原子核验；
/// - 仅借用由 `CoreDeviceDriver` 托管的 `ManagedProcessHandle`，不在 `close()` 内调用 `handle.closeStdin()`；驱动在 `stop()` 中须先 `detachControlConnection` 再关闭 stdin 管道。
internal final class CoreDeviceControlConnection: ControlConnection, @unchecked Sendable {
    private struct State {
        var handle: (any ManagedProcessHandle)?
        var open: Bool
    }

    public let connectionID: UUID
    private let lock: OSAllocatedUnfairLock<State>
    private let deadlineWindowMillis: UInt64

    internal init(
        handle: any ManagedProcessHandle,
        connectionID: UUID = UUID(),
        deadlineWindowMillis: UInt64 = 1_500
    ) {
        self.connectionID = connectionID
        self.deadlineWindowMillis = deadlineWindowMillis
        let running = handle.isRunning
        self.lock = OSAllocatedUnfairLock(initialState: State(handle: running ? handle : nil, open: running))
    }

    public var isOpen: Bool {
        lock.withLock { state in
            state.open && (state.handle?.isRunning ?? false)
        }
    }

    public func close() {
        lock.withLock { state in
            state.open = false
            state.handle = nil
        }
    }

    public func write(_ payload: InputCommandPayload, capability: CommitWriteCapability) -> ControlWriteOutcome {
        guard capability.authorizeSingleWrite(on: self, payload: payload) else {
            return .notSent(reason: "写入能力凭据无效、已过期、已消费或与连接/负载不匹配")
        }
        guard let (method, params) = CoreDeviceControlTranslator.translate(payload) else {
            return .notSent(reason: "CoreDevice 控制通道不支持该输入动作")
        }

        let nowMillis = UInt64(Date().timeIntervalSince1970 * 1000)
        let message = BridgeRequestMessage(
            deviceID: payload.session.deviceID,
            sessionGeneration: payload.session.generation,
            deadlineEpochMillis: nowMillis + deadlineWindowMillis,
            method: method,
            parameters: params
        )
        let encoded: Data
        do {
            encoded = try BridgePipeCodec.encodeRequest(message)
        } catch {
            return .notSent(reason: "CoreDevice 控制报文编码失败：\(error)")
        }

        return lock.withLock { state in
            guard state.open, let handle = state.handle, handle.isRunning else {
                state.open = false
                state.handle = nil
                return .notSent(reason: "iPhone 桥接进程未连接或已关闭")
            }
            do {
                try handle.writeStdin(encoded)
                return .committed
            } catch {
                // `writeStdin` 抛出时无法保证 0 字节离开本进程，按 fail-closed 归类为 `.deliveryUnknown` 并永久关闭本连接。
                state.open = false
                state.handle = nil
                return .deliveryUnknown(reason: "iPhone 桥接控制写入失败：\(error)")
            }
        }
    }
}

/// 私有 AF_UNIX 流式视频接收端（位于专用后台串行队列，不经过 MainActor 或 DeviceSession actor）。
final class PrivateUnixVideoServer: @unchecked Sendable {
    let directoryURL: URL
    let socketPath: String

    private let ioQueue: DispatchQueue
    private let stateLock = OSAllocatedUnfairLock(initialState: (listenFD: Int32(-1), clientFD: Int32(-1), stopped: false))
    private let onPacket: @Sendable (CoreDeviceVideoFramePacket) -> Void
    private let onStreamInterrupted: @Sendable (String) -> Void

    init(
        deviceID: UUID,
        onPacket: @escaping @Sendable (CoreDeviceVideoFramePacket) -> Void,
        onStreamInterrupted: @escaping @Sendable (String) -> Void
    ) throws {
        // AF_UNIX 路径最大约 104 字节，使用短临时目录名避免 sun_path 截断。
        let shortID = String(deviceID.uuidString.prefix(8)).lowercased()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-\(shortID)-\(UInt32.random(in: 1000...9999))", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let sockURL = dir.appendingPathComponent("v.sock")
        let path = sockURL.path

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            try? FileManager.default.removeItem(at: dir)
            throw CoreDeviceDriverError.socketSetupFailed("socket() failed: errno=\(errno)")
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxLen else {
            Darwin.close(fd)
            try? FileManager.default.removeItem(at: dir)
            throw CoreDeviceDriverError.socketSetupFailed("AF_UNIX path too long")
        }

        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen) { dest in
                for i in 0..<pathBytes.count {
                    dest[i] = pathBytes[i]
                }
                dest[pathBytes.count] = 0
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            Darwin.close(fd)
            try? FileManager.default.removeItem(at: dir)
            throw CoreDeviceDriverError.socketSetupFailed("bind() failed: errno=\(err)")
        }

        // 仅允许当前用户连接此私有视频套接字（0600）。
        _ = Darwin.chmod(path, 0o600)

        guard Darwin.listen(fd, 1) == 0 else {
            let err = errno
            Darwin.close(fd)
            try? FileManager.default.removeItem(at: dir)
            throw CoreDeviceDriverError.socketSetupFailed("listen() failed: errno=\(err)")
        }

        self.directoryURL = dir
        self.socketPath = path
        self.ioQueue = DispatchQueue(label: "com.flyn.applebridge.videoio.\(shortID)", qos: .userInteractive)
        self.onPacket = onPacket
        self.onStreamInterrupted = onStreamInterrupted
        self.stateLock.withLock { $0.listenFD = fd }
    }

    func startAccepting() {
        ioQueue.async { [weak self] in
            self?.acceptAndReadLoop()
        }
    }

    func stop() {
        let fds = stateLock.withLock { state -> (Int32, Int32) in
            state.stopped = true
            let l = state.listenFD
            let c = state.clientFD
            state.listenFD = -1
            state.clientFD = -1
            return (l, c)
        }
        if fds.1 >= 0 {
            _ = Darwin.shutdown(fds.1, SHUT_RDWR)
            Darwin.close(fds.1)
        }
        if fds.0 >= 0 {
            _ = Darwin.shutdown(fds.0, SHUT_RDWR)
            Darwin.close(fds.0)
        }
        try? FileManager.default.removeItem(at: directoryURL)
    }

    deinit {
        stop()
    }

    private func acceptAndReadLoop() {
        let listenFD = stateLock.withLock { $0.listenFD }
        guard listenFD >= 0 else { return }

        var clientAddr = sockaddr_un()
        var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.accept(listenFD, sockPtr, &clientLen)
            }
        }
        guard clientFD >= 0 else {
            let isStopped = stateLock.withLock { $0.stopped }
            if !isStopped {
                onStreamInterrupted("视频通道 accept 失败 (errno=\(errno))")
            }
            return
        }

        let shouldContinue = stateLock.withLock { state -> Bool in
            if state.stopped { return false }
            state.clientFD = clientFD
            return true
        }
        guard shouldContinue else {
            Darwin.close(clientFD)
            return
        }

        var demuxer = CoreDeviceVideoStreamDemuxer()
        var readBuffer = [UInt8](repeating: 0, count: 65536)
        var interruptionReason: String?

        while true {
            let bytesRead = readBuffer.withUnsafeMutableBytes { buf in
                Darwin.read(clientFD, buf.baseAddress, buf.count)
            }
            if bytesRead > 0 {
                let chunk = Data(readBuffer[0..<bytesRead])
                do {
                    let packets = try demuxer.feed(chunk)
                    for packet in packets {
                        onPacket(packet)
                    }
                } catch {
                    interruptionReason = "iPhone 视频帧解析失败：\(error)"
                    break
                }
            } else if bytesRead == 0 {
                let isStopped = stateLock.withLock { $0.stopped }
                if !isStopped {
                    do {
                        try demuxer.checkCleanEOF()
                        interruptionReason = "iPhone 视频流意外断开（EOF）"
                    } catch {
                        interruptionReason = "iPhone 视频流中段截断：\(error)"
                    }
                }
                break
            } else if errno == EINTR {
                continue
            } else {
                let isStopped = stateLock.withLock { $0.stopped }
                if !isStopped {
                    interruptionReason = "iPhone 视频通道读取中断 (errno=\(errno))"
                }
                break
            }
        }

        stateLock.withLock { state in
            if state.clientFD == clientFD {
                state.clientFD = -1
            }
        }
        Darwin.close(clientFD)

        if let reason = interruptionReason, !stateLock.withLock({ $0.stopped }) {
            onStreamInterrupted(reason)
        }
    }
}

/// 真实 iPhone CoreDevice 路线 B 驱动连接摘要。
public struct CoreDeviceConnectionReport: Sendable, Equatable {
    public let session: SessionKey
    public let productType: String
    public let displayServiceAvailable: Bool
    public let indigoHIDAvailable: Bool
    public let indigoConnected: Bool
    public let initialDisplaySize: PixelSize
    public let videoStarted: Bool
    public let isViewOnly: Bool
}

/// 停止驱动时的脱敏清理报告。
public struct CoreDeviceStopReport: Sendable, Equatable {
    public let activeMediaSessionsAfterStop: Int
    public let rtpPacketsReceived: UInt64
    public let accessUnitsSent: UInt64
    public let decodedFrames: UInt64
}

/// 单台真实 iPhone 的 CoreDevice 路线 B 驱动（DisplayService HEVC + Indigo HID）。
///
/// 关键架构边界：
/// - 桥接进程仅通过 `ProcessSupervisor` 启动与回收，写入原子账本并支持崩溃后清理；
/// - 视频热路径在 `PrivateUnixVideoServer` 串行队列 → `VideoToolboxDecoder` 串行队列 → `LatestFrameSlot` 运行，不经过 MainActor 或 `DeviceSession` actor；
/// - 输入热路径经 `DeviceInputExecutor` → `DevicePermitStateMachine` 一次性令牌核验后由内部不可重绑定 `CoreDeviceControlConnection` 写入桥接 stdin；
/// - `isViewOnly == true` 时同时在 Swift 分发层与 Python 桥双层阻断输入。
public actor CoreDeviceDriver {
    public nonisolated let deviceID: UUID
    public nonisolated let session: DeviceSession
    public nonisolated let frameSlot: LatestFrameSlot
    public nonisolated let decoder: VideoToolboxDecoder

    /// 只读连接状态投影（禁止对外暴露可写 `ControlConnection` 引用）。
    public nonisolated var isControlConnected: Bool {
        session.currentPermitSnapshot.activeConnectionID != nil
    }

    private let identity: DeviceIdentityToken
    private let supervisor: ProcessSupervisor
    private let launchOptions: CoreDeviceBridgeLaunchOptions
    private let bindingVerifier: DeviceBindingVerifier
    private let timeline: EventTimeline
    private let clock: any MonotonicClock

    private var processEntryID: UUID?
    private var processHandle: (any ManagedProcessHandle)?
    private var videoServer: PrivateUnixVideoServer?
    private var isStopped: Bool = false
    private var lastVerifiedProfile: CoreDeviceIdentityProfile?
    private var cleanViewOnlyPause: CleanViewOnlyPauseQualification?
    private var pendingCleanDetach: PendingDetachContext?
    private var controlChannelPermanentlyRetired: Bool = false
    private var desiredViewOnly: Bool?
    private var isApplyingViewOnly: Bool = false
    private var viewOnlyWaiters: [CheckedContinuation<Void, Never>] = []
    private var metadataSyncContinuation: AsyncStream<FrameSnapshot>.Continuation?
    private var metadataSyncTask: Task<Void, Never>?
    private let syncedGeoLock = OSAllocatedUnfairLock<(PixelSize, VideoOrientation)?>(initialState: nil)

    private struct CleanViewOnlyPauseQualification: Sendable {
        let ownerToRestore: InputOwner
        let expectedSession: SessionKey
        let expectedAuthSequence: UInt64
        let expectedConnectionEpoch: UInt64
    }

    private struct PendingDetachContext: Sendable {
        let ownerToRestore: InputOwner
        let sessionBeforeDetach: SessionKey
        let authSeqAfterDetach: UInt64
        let epochAfterDetach: UInt64
    }

    private struct VideoStreamTrackingState: Sendable {
        var interrupted: Bool = false
        var activeSession: SessionKey
    }

    private struct PendingControlResumeTicket: Sendable {
        let session: SessionKey
        let connectionEpoch: UInt64
        let expectedAuthSequence: UInt64
        let ownerToRestore: InputOwner?
    }

    private let videoStreamStateLock: OSAllocatedUnfairLock<VideoStreamTrackingState>
    private let pendingControlResumeLock = OSAllocatedUnfairLock<PendingControlResumeTicket?>(initialState: nil)

    private struct PendingRequest {
        let expectedSession: SessionKey
        let continuation: CheckedContinuation<BridgeResponseMessage, Error>
    }

    private let pendingLock = OSAllocatedUnfairLock<[UUID: PendingRequest]>(initialState: [:])

    public init(
        record: DeviceRecord,
        identity: DeviceIdentityToken,
        isViewOnly: Bool,
        supervisor: ProcessSupervisor,
        launchOptions: CoreDeviceBridgeLaunchOptions,
        bindingVerifier: DeviceBindingVerifier = DeviceBindingVerifier(),
        timeline: EventTimeline = EventTimeline(),
        clock: any MonotonicClock = SystemMonotonicClock(),
        initialScreenLockState: ScreenLockState = .defaultUnknown
    ) {
        let session = DeviceSession(
            record: record,
            isViewOnly: isViewOnly,
            bindingRequired: !isViewOnly,
            authorizationPolicy: .authorizedUntilRevoked,
            initialCapabilities: isViewOnly ? .viewOnly(reason: "仅投屏模式已关闭控制") : Capabilities(),
            initialTier: .control,
            activeOwner: .localUser,
            initialScreenLockState: initialScreenLockState,
            clock: clock,
            initialConnection: nil
        )
        let frameSlot = LatestFrameSlot(deviceID: record.id)
        let initialKey = session.currentSnapshot.session
        let decoder = VideoToolboxDecoder(
            deviceID: record.id,
            initialSession: initialKey,
            frameSlot: frameSlot,
            clock: clock
        )

        self.deviceID = record.id
        self.identity = identity
        self.session = session
        self.frameSlot = frameSlot
        self.decoder = decoder
        self.supervisor = supervisor
        self.launchOptions = launchOptions
        self.bindingVerifier = bindingVerifier
        self.timeline = timeline
        self.clock = clock
        self.videoStreamStateLock = OSAllocatedUnfairLock(
            initialState: VideoStreamTrackingState(
                interrupted: false,
                activeSession: initialKey
            )
        )
    }

    /// 建立 CoreDevice 隧道、核对设备身份与能力，并启动 DisplayService HEVC 视频流。
    public func start(startVideo: Bool = true) async throws -> CoreDeviceConnectionReport {
        isStopped = false
        cleanViewOnlyPause = nil
        controlChannelPermanentlyRetired = false
        pendingControlResumeLock.withLock { $0 = nil }
        let currentSession = await session.currentSessionKey()
        let isViewOnly = session.currentSnapshot.isViewOnly
        videoStreamStateLock.withLock { state in
            state.interrupted = false
            state.activeSession = currentSession
        }

        // 1. 准备私有 AF_UNIX 视频通道（权限 0700 / 0600），并登记到 ProcessSupervisor 临时文件账本。
        let decoderRef = self.decoder
        let sessionRef = self.session
        let timelineRef = self.timeline
        let driverDeviceID = self.deviceID
        let streamLock = self.videoStreamStateLock
        let resumeTicketLock = self.pendingControlResumeLock

        let server = try PrivateUnixVideoServer(
            deviceID: deviceID,
            onPacket: { packet in
                let streamState = streamLock.withLock { $0 }
                guard !streamState.interrupted else { return }
                let liveSession = sessionRef.currentSnapshot.session
                // 严格要求视频包携带当前精确会话代次，彻底杜绝旧代次历史包重放满足新连接的新帧控制门禁（P0-B）。
                guard liveSession == streamState.activeSession,
                      packet.sessionGeneration == liveSession.generation else {
                    return
                }
                decoderRef.enqueue(
                    packet.unit,
                    for: liveSession,
                    orientation: packet.orientation.isKnown ? packet.orientation : nil
                )
            },
            onStreamInterrupted: { [weak self] reason in
                let shouldHandle = streamLock.withLock { state -> Bool in
                    guard !state.interrupted else { return false }
                    state.interrupted = true
                    return true
                }
                guard shouldHandle else { return }
                resumeTicketLock.withLock { $0 = nil }
                // 先在权威状态机同步摘除控制连接（与任何在途 write 全序串行），再异步推进视频中断态。
                sessionRef.detachControlConnection(allowTrustedCancel: false, reason: reason)
                decoderRef.markStreamInterrupted()
                timelineRef.record(
                    deviceID: driverDeviceID,
                    category: "CoreDeviceDriver",
                    level: .warning,
                    message: reason
                )
                Task { [weak self] in
                    await self?.handleVideoStreamInterrupted(reason: reason)
                }
            }
        )
        self.videoServer = server
        server.startAccepting()

        // 单一 FIFO 通道串行向 DeviceSession 投递首帧与几何变化元数据；首帧核对通过后仅在存在有效未中断票据且仍处于 `.awaitingBinding` 时
        // 使用受护栏保护的 `enableControl(capabilities: nil, ..., expectedStateRevision:, requireAwaitingBinding: true)` 原子启控。
        metadataSyncContinuation?.finish()
        metadataSyncTask?.cancel()
        syncedGeoLock.withLock { $0 = nil }
        let geoLock = self.syncedGeoLock
        let clockRef = self.clock
        let (metadataStream, metadataContinuation) = AsyncStream.makeStream(of: FrameSnapshot.self)
        self.metadataSyncContinuation = metadataContinuation
        self.metadataSyncTask = Task {
            for await snapshot in metadataStream {
                guard !streamLock.withLock({ $0.interrupted }) else { break }
                guard await sessionRef.currentSessionKey() == snapshot.session else { continue }
                let accepted = await sessionRef.acceptFrameMetadata(
                    session: snapshot.session,
                    frameID: snapshot.frameID,
                    sourceSize: snapshot.sourceSize,
                    orientation: snapshot.orientation,
                    activeCrop: snapshot.activeCrop,
                    receivedAtNanoseconds: snapshot.receivedAtNanoseconds
                )
                guard accepted != nil else {
                    geoLock.withLock { current in
                        if let existing = current, existing.0 == snapshot.sourceSize && existing.1 == snapshot.orientation {
                            current = nil
                        }
                    }
                    continue
                }
                guard !streamLock.withLock({ $0.interrupted }),
                      let ticket = resumeTicketLock.withLock({ $0 }) else { continue }
                let snap = sessionRef.currentPermitSnapshot
                guard !snap.isViewOnly,
                      snap.session == ticket.session,
                      snap.connectionEpoch == ticket.connectionEpoch,
                      snap.authorizationSequence == ticket.expectedAuthSequence,
                      snap.activeConnectionID != nil,
                      snap.videoState.isReady,
                      !snap.requiresFreshFrameForControl,
                      !snap.videoInputFrozen,
                      case .awaitingBinding = snap.controlState,
                      (!snap.bindingRequired || snap.bindingProof?.isValid(at: clockRef.nowNanoseconds()) == true) else {
                    if snap.session != ticket.session
                        || snap.connectionEpoch != ticket.connectionEpoch
                        || snap.authorizationSequence != ticket.expectedAuthSequence {
                        resumeTicketLock.withLock { current in
                            if current?.connectionEpoch == ticket.connectionEpoch {
                                current = nil
                            }
                        }
                    }
                    continue
                }
                let enabled = await sessionRef.enableControl(
                    capabilities: nil,
                    expectedSession: ticket.session,
                    expectedConnectionEpoch: ticket.connectionEpoch,
                    expectedStateRevision: snap.stateRevision,
                    requireAwaitingBinding: true
                )
                resumeTicketLock.withLock { current in
                    if current?.connectionEpoch == ticket.connectionEpoch {
                        current = nil
                    }
                }
                if enabled, let ownerToRestore = ticket.ownerToRestore {
                    let afterEnable = sessionRef.currentPermitSnapshot
                    if afterEnable.session == ticket.session,
                       afterEnable.connectionEpoch == ticket.connectionEpoch,
                       afterEnable.controlState.isReady,
                       !afterEnable.isInputAuthorized,
                       afterEnable.screenLockState.allowsRegularInput {
                        _ = await sessionRef.grantInputAuthorization(
                            owner: ownerToRestore,
                            expectedSession: ticket.session,
                            expectedConnectionEpoch: ticket.connectionEpoch,
                            expectedAuthorizationSequence: ticket.expectedAuthSequence
                        )
                    }
                }
            }
        }

        frameSlot.setOnFrameAvailable { snapshot in
            guard !streamLock.withLock({ $0.interrupted }) else { return }
            let permitSnap = sessionRef.currentPermitSnapshot
            let awaitingFreshFrame = permitSnap.requiresFreshFrameForControl || permitSnap.videoInputFrozen
            let needsSync = geoLock.withLock { current -> Bool in
                if !awaitingFreshFrame,
                   let current,
                   current.0 == snapshot.sourceSize && current.1 == snapshot.orientation {
                    return false
                }
                current = (snapshot.sourceSize, snapshot.orientation)
                return true
            }
            if needsSync {
                metadataContinuation.yield(snapshot)
            }
        }

        // 2. 通过 ProcessSupervisor 启动桥接子进程（绝不把 UDID 放进命令行参数）。
        let spec = ProcessLaunchSpec(
            role: .iPhoneBridge,
            deviceID: deviceID,
            sessionGeneration: currentSession.generation,
            executablePath: launchOptions.executablePath,
            arguments: launchOptions.arguments,
            environment: launchOptions.environment,
            tempFilePaths: [server.socketPath, server.directoryURL.path]
        )

        let spawned = try await supervisor.spawnWithHandle(
            spec,
            onStdoutLine: { [weak self] lineData in
                self?.handleBridgeStdoutLine(lineData)
            },
            onUnexpectedExit: { [weak self] _, exitCode in
                Task {
                    await self?.handleBridgeUnexpectedExit(exitCode: exitCode)
                }
            }
        )
        self.processEntryID = spawned.entry.id
        self.processHandle = spawned.handle

        do {
            // 3. 经私有 stdin 管道发起 connect（传入 UDID 核对同机与能力）。
            let connectResp = try await sendRPC(
                method: "connect",
                parameters: [
                    "udid": identity.unsafeRawValue,
                    "viewOnly": isViewOnly ? "true" : "false"
                ],
                sessionKey: currentSession
            )

            let productType = connectResp.payload["productType"] ?? "iPhone"
            let hasDisplay = connectResp.payload["displayServiceAvailable"] == "true"
            let hasIndigo = connectResp.payload["indigoHIDAvailable"] == "true"
            let indigoConnected = connectResp.payload["indigoConnected"] == "true"
            let width = Int(connectResp.payload["width"] ?? "0") ?? 0
            let height = Int(connectResp.payload["height"] ?? "0") ?? 0
            let rsdToken = connectResp.payload["rsdSessionToken"] ?? "rsd-session"

            let profile = CoreDeviceIdentityProfile(
                verifiedIdentity: identity,
                modelIdentifier: productType,
                displayName: session.currentSnapshot.record.displayName,
                developerModeEnabled: true,
                ddiMounted: hasDisplay || hasIndigo,
                indigoHIDAvailable: hasIndigo,
                displayServiceAvailable: hasDisplay
            )
            self.lastVerifiedProfile = profile

            if !isViewOnly && !videoStreamStateLock.withLock({ $0.interrupted }) {
                let bindingOutcome = bindingVerifier.verifyRouteBBinding(
                    coreDevice: profile,
                    expectedIdentity: identity,
                    rsdSessionToken: rsdToken,
                    nowNanoseconds: clock.nowNanoseconds()
                )
                switch bindingOutcome {
                case .verified(let proof):
                    let caps = bindingVerifier.buildCapabilities(
                        route: .routeBUnifiedCoreDevice,
                        profile: profile,
                        hasVerifiedBinding: true
                    )
                    if indigoConnected {
                        let conn = CoreDeviceControlConnection(handle: spawned.handle)
                        if let epoch = session.attachControlConnection(conn) {
                            let attachedSnap = session.currentPermitSnapshot
                            if attachedSnap.session == currentSession,
                               attachedSnap.connectionEpoch == epoch,
                               attachedSnap.isInputAuthorized {
                                let proofOK = await session.setBindingProof(
                                    proof,
                                    expectedSession: currentSession,
                                    expectedConnectionEpoch: epoch
                                )
                                if proofOK {
                                    let preEnableSnap = session.currentPermitSnapshot
                                    if preEnableSnap.session == currentSession,
                                       preEnableSnap.connectionEpoch == epoch,
                                       preEnableSnap.authorizationSequence == attachedSnap.authorizationSequence,
                                       preEnableSnap.isInputAuthorized {
                                        pendingControlResumeLock.withLock {
                                            $0 = PendingControlResumeTicket(
                                                session: currentSession,
                                                connectionEpoch: epoch,
                                                expectedAuthSequence: attachedSnap.authorizationSequence,
                                                ownerToRestore: nil
                                            )
                                        }
                                        let enabled = await session.enableControl(
                                            capabilities: caps,
                                            expectedSession: currentSession,
                                            expectedConnectionEpoch: epoch,
                                            expectedStateRevision: preEnableSnap.stateRevision
                                        )
                                        if !enabled || session.currentPermitSnapshot.controlState.isReady {
                                            pendingControlResumeLock.withLock { current in
                                                if current?.connectionEpoch == epoch { current = nil }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        _ = await session.disableControl(
                            reason: "Indigo HID 未连接",
                            capabilities: caps,
                            controlState: .fault(reason: "Indigo HID 未连接", recoverable: true)
                        )
                    }
                case .rejected(let reason):
                    let caps = bindingVerifier.buildCapabilities(
                        route: .routeBUnifiedCoreDevice,
                        profile: profile,
                        hasVerifiedBinding: false
                    )
                    _ = await session.disableControl(
                        reason: reason.userMessage,
                        capabilities: caps,
                        controlState: .awaitingBinding(reason: reason.userMessage)
                    )
                }
            }

            // 4. 启动 DisplayService HEVC 视频流到私有 AF_UNIX 通道。
            var videoStarted = false
            if startVideo && hasDisplay {
                _ = try await sendRPC(
                    method: "start_video",
                    parameters: [
                        "videoSocketPath": server.socketPath,
                        "displayID": "\(launchOptions.displayID)"
                    ],
                    sessionKey: currentSession
                )
                videoStarted = true
            }

            return CoreDeviceConnectionReport(
                session: currentSession,
                productType: productType,
                displayServiceAvailable: hasDisplay,
                indigoHIDAvailable: hasIndigo,
                indigoConnected: indigoConnected,
                initialDisplaySize: PixelSize(width: width, height: height),
                videoStarted: videoStarted,
                isViewOnly: isViewOnly
            )
        } catch {
            _ = await stop()
            throw error
        }
    }

    /// 在进入仅投屏前经权威单锁原子摘除控制连接并核对健康资格（`detachControlConnectionWithReceipt`），
    /// 彻底消除 `activeGesture == nil` 快照检查与实际摘除之间的并发手势窗口（PR #35 Round 3 P1-B）。
    private func detachForViewOnlyPreservingQualificationIfHealthy(reason: String) {
        if pendingCleanDetach != nil {
            if session.currentPermitSnapshot.activeConnectionID != nil {
                _ = session.detachControlConnection(allowTrustedCancel: false, reason: reason)
            }
            return
        }
        let fastSnap = session.currentPermitSnapshot
        if fastSnap.isViewOnly {
            if fastSnap.activeConnectionID != nil {
                _ = session.detachControlConnection(allowTrustedCancel: false, reason: reason)
                cleanViewOnlyPause = nil
                controlChannelPermanentlyRetired = true
            }
            return
        }
        let previousTicket = pendingControlResumeLock.withLock { current -> PendingControlResumeTicket? in
            let prev = current
            current = nil
            return prev
        }

        let receipt = session.detachControlConnectionWithReceipt(allowTrustedCancel: false, reason: reason)
        var qualifiedOwner: InputOwner?
        if !controlChannelPermanentlyRetired && !receipt.wasViewOnly {
            if receipt.hadActiveConnection,
               receipt.activeConnectionWasOpen,
               !receipt.hadActiveGesture,
               receipt.wasControlReady,
               receipt.wasInputAuthorized,
               let owner = receipt.previousOwner {
                qualifiedOwner = owner
            } else if let previousTicket,
                      receipt.hadActiveConnection,
                      receipt.activeConnectionWasOpen,
                      !receipt.hadActiveGesture,
                      receipt.session == previousTicket.session,
                      receipt.previousConnectionEpoch == previousTicket.connectionEpoch,
                      receipt.previousAuthorizationSequence == previousTicket.expectedAuthSequence,
                      receipt.wasAwaitingBinding,
                      let owner = previousTicket.ownerToRestore ?? receipt.previousOwner {
                qualifiedOwner = owner
            } else if let existingPause = cleanViewOnlyPause,
                      !receipt.hadActiveConnection,
                      !receipt.hadActiveGesture,
                      receipt.session == existingPause.expectedSession,
                      receipt.previousConnectionEpoch == existingPause.expectedConnectionEpoch,
                      receipt.previousAuthorizationSequence == existingPause.expectedAuthSequence {
                // PR #36 P1-1：退出仅投屏 RPC 尚未返回（尚未挂载新控制连接）即并发切回仅投屏，
                // 且期间未发生任何外部撤权/禁控/锁屏/换代，沿用既有健康暂停资格，绝不误判为永久退役。
                cleanViewOnlyPause = nil
                qualifiedOwner = existingPause.ownerToRestore
            } else {
                cleanViewOnlyPause = nil
                if receipt.hadActiveGesture
                    || (receipt.hadActiveConnection && !receipt.activeConnectionWasOpen)
                    || !receipt.hadActiveConnection {
                    controlChannelPermanentlyRetired = true
                }
            }
        }

        if let qualifiedOwner,
           receipt.newConnectionEpoch == receipt.previousConnectionEpoch &+ 1,
           receipt.newAuthorizationSequence == receipt.previousAuthorizationSequence &+ 1 {
            pendingCleanDetach = PendingDetachContext(
                ownerToRestore: qualifiedOwner,
                sessionBeforeDetach: receipt.session,
                authSeqAfterDetach: receipt.newAuthorizationSequence,
                epochAfterDetach: receipt.newConnectionEpoch
            )
        } else {
            pendingCleanDetach = nil
            cleanViewOnlyPause = nil
        }
    }

    /// 切换仅投屏模式（单飞行串行合并、重复进入仅投屏幂等、单锁原子摘除校验）：
    /// - 进入仅投屏时先经 `detachControlConnectionWithReceipt` 在权威单锁内原子核对健康态并关闭控制连接，再推进会话代次并通知桥接关闭 HID；
    /// - 重复调用 `setViewOnly(true)` 保持幂等，不重复推进代次与授权序号，不误伤既有暂停资格；
    /// - 全周期核对 `(expectedSession, expectedConnectionEpoch, expectedAuthSequence)`（覆盖仅投屏期间及跨 RPC 等待窗口的外部显式撤权/禁控），
    ///   且退出仅投屏时必须由桥接重建 Indigo HID、返回新同机令牌并通过核验，才挂载全新 `CoreDeviceControlConnection` 并等待当前精确代次的新帧。
    public func setViewOnly(_ viewOnly: Bool) async {
        if viewOnly {
            detachForViewOnlyPreservingQualificationIfHealthy(reason: "仅投屏模式已关闭控制")
        }
        desiredViewOnly = viewOnly

        if isApplyingViewOnly {
            await withCheckedContinuation { continuation in
                viewOnlyWaiters.append(continuation)
            }
            return
        }

        isApplyingViewOnly = true
        defer {
            isApplyingViewOnly = false
            let waiters = viewOnlyWaiters
            viewOnlyWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }

        while let target = desiredViewOnly {
            desiredViewOnly = nil
            if target {
                if pendingCleanDetach == nil && session.currentPermitSnapshot.isViewOnly {
                    if session.currentPermitSnapshot.activeConnectionID != nil {
                        _ = session.detachControlConnection(allowTrustedCancel: false, reason: "仅投屏模式已关闭控制")
                        cleanViewOnlyPause = nil
                        controlChannelPermanentlyRetired = true
                    }
                    continue
                }
                detachForViewOnlyPreservingQualificationIfHealthy(reason: "仅投屏模式已关闭控制")

                await session.setViewOnly(true)
                let key = await session.currentSessionKey()
                let postViewOnlySnap = session.currentPermitSnapshot
                if let detachCtx = pendingCleanDetach {
                    pendingCleanDetach = nil
                    if !controlChannelPermanentlyRetired,
                       postViewOnlySnap.isViewOnly,
                       postViewOnlySnap.session.generation == detachCtx.sessionBeforeDetach.generation &+ 1,
                       postViewOnlySnap.connectionEpoch == detachCtx.epochAfterDetach,
                       postViewOnlySnap.authorizationSequence == detachCtx.authSeqAfterDetach &+ 1 {
                        cleanViewOnlyPause = CleanViewOnlyPauseQualification(
                            ownerToRestore: detachCtx.ownerToRestore,
                            expectedSession: postViewOnlySnap.session,
                            expectedAuthSequence: postViewOnlySnap.authorizationSequence,
                            expectedConnectionEpoch: postViewOnlySnap.connectionEpoch
                        )
                    } else {
                        cleanViewOnlyPause = nil
                    }
                }

                videoStreamStateLock.withLock { state in
                    state.activeSession = key
                }
                decoder.adoptSessionKey(key)
                syncedGeoLock.withLock { $0 = nil }
                _ = try? await sendRPC(
                    method: "set_view_only",
                    parameters: ["viewOnly": "true"],
                    sessionKey: key
                )
                continue
            }

            // 退出仅投屏前先核对仅投屏期间或并发切换合并窗口内是否发生外部显式撤权/禁控/锁屏/换代。
            if let detachCtx = pendingCleanDetach {
                pendingCleanDetach = nil
                let preExitSnap = session.currentPermitSnapshot
                if !controlChannelPermanentlyRetired,
                   preExitSnap.session == detachCtx.sessionBeforeDetach,
                   preExitSnap.connectionEpoch == detachCtx.epochAfterDetach,
                   preExitSnap.authorizationSequence == detachCtx.authSeqAfterDetach {
                    cleanViewOnlyPause = CleanViewOnlyPauseQualification(
                        ownerToRestore: detachCtx.ownerToRestore,
                        expectedSession: preExitSnap.session,
                        expectedAuthSequence: preExitSnap.authorizationSequence,
                        expectedConnectionEpoch: preExitSnap.connectionEpoch
                    )
                } else {
                    cleanViewOnlyPause = nil
                    controlChannelPermanentlyRetired = true
                }
            } else if let pause = cleanViewOnlyPause {
                let preExitSnap = session.currentPermitSnapshot
                if preExitSnap.session != pause.expectedSession
                    || preExitSnap.connectionEpoch != pause.expectedConnectionEpoch
                    || preExitSnap.authorizationSequence != pause.expectedAuthSequence {
                    cleanViewOnlyPause = nil
                    controlChannelPermanentlyRetired = true
                }
            }
            await session.setViewOnly(false)
            let key = await session.currentSessionKey()
            videoStreamStateLock.withLock { state in
                state.activeSession = key
            }
            let resp = try? await sendRPC(
                method: "set_view_only",
                parameters: ["viewOnly": "false"],
                sessionKey: key
            )
            if desiredViewOnly != nil {
                continue
            }
            guard !isStopped,
                  !videoStreamStateLock.withLock({ $0.interrupted }),
                  !session.currentSnapshot.isViewOnly,
                  session.currentPermitSnapshot.activeConnectionID == nil else {
                continue
            }

            // 跨 RPC await 返回后必须再次核对全周期暂停资格（捕获在途 RPC 期间发生的外部显式撤权/禁控/锁屏/换代）。
            let beforeAttachSnap = session.currentPermitSnapshot
            let indigoReconnected = resp?.payload["indigoConnected"] == "true"
            let rsdToken = resp?.payload["rsdSessionToken"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !controlChannelPermanentlyRetired,
                  let pause = cleanViewOnlyPause,
                  beforeAttachSnap.session == pause.expectedSession,
                  beforeAttachSnap.connectionEpoch == pause.expectedConnectionEpoch,
                  beforeAttachSnap.authorizationSequence == pause.expectedAuthSequence,
                  let handle = processHandle,
                  handle.isRunning,
                  indigoReconnected,
                  !rsdToken.isEmpty,
                  let profile = lastVerifiedProfile else {
                let priorPause = cleanViewOnlyPause
                cleanViewOnlyPause = nil
                pendingControlResumeLock.withLock { $0 = nil }
                if let priorPause,
                   (beforeAttachSnap.session != priorPause.expectedSession
                       || beforeAttachSnap.connectionEpoch != priorPause.expectedConnectionEpoch
                       || beforeAttachSnap.authorizationSequence != priorPause.expectedAuthSequence) {
                    controlChannelPermanentlyRetired = true
                }
                if case .disabled = beforeAttachSnap.controlState {
                    continue
                }
                if case .fault = beforeAttachSnap.controlState {
                    continue
                }
                let reason = "退出仅投屏后尚未重新建立已核验 Indigo HID 控制通道"
                let blockedCaps = lastVerifiedProfile.map {
                    bindingVerifier.buildCapabilities(route: .routeBUnifiedCoreDevice, profile: $0, hasVerifiedBinding: false)
                }
                _ = await session.disableControl(
                    reason: reason,
                    capabilities: blockedCaps,
                    controlState: .awaitingBinding(reason: reason)
                )
                continue
            }

            let bindingOutcome = bindingVerifier.verifyRouteBBinding(
                coreDevice: profile,
                expectedIdentity: identity,
                rsdSessionToken: rsdToken,
                nowNanoseconds: clock.nowNanoseconds()
            )
            guard case .verified(let freshProof) = bindingOutcome else {
                cleanViewOnlyPause = nil
                pendingControlResumeLock.withLock { $0 = nil }
                let reason = "退出仅投屏后同机核对未通过，保持禁控"
                let blockedCaps = bindingVerifier.buildCapabilities(
                    route: .routeBUnifiedCoreDevice,
                    profile: profile,
                    hasVerifiedBinding: false
                )
                _ = await session.disableControl(
                    reason: reason,
                    capabilities: blockedCaps,
                    controlState: .awaitingBinding(reason: reason)
                )
                continue
            }

            cleanViewOnlyPause = nil
            let caps = bindingVerifier.buildCapabilities(
                route: .routeBUnifiedCoreDevice,
                profile: profile,
                hasVerifiedBinding: true
            )
            let freshConn = CoreDeviceControlConnection(handle: handle)
            guard let newEpoch = session.attachControlConnection(freshConn) else { continue }
            syncedGeoLock.withLock { $0 = nil }
            let postAttachSnap = session.currentPermitSnapshot
            // 确认 attachControlConnection 期间未夹杂并发外部撤权。
            guard postAttachSnap.session == pause.expectedSession,
                  postAttachSnap.connectionEpoch == newEpoch,
                  postAttachSnap.authorizationSequence == pause.expectedAuthSequence &+ 1 else {
                session.detachControlConnection(allowTrustedCancel: false, reason: "恢复控制期间检测到并发撤权或换代")
                controlChannelPermanentlyRetired = true
                continue
            }
            let proofOK = await session.setBindingProof(
                freshProof,
                expectedSession: key,
                expectedConnectionEpoch: newEpoch
            )
            guard proofOK else { continue }
            let preEnableSnap = session.currentPermitSnapshot
            guard preEnableSnap.session == key,
                  preEnableSnap.connectionEpoch == newEpoch,
                  preEnableSnap.authorizationSequence == postAttachSnap.authorizationSequence else {
                continue
            }
            pendingControlResumeLock.withLock {
                $0 = PendingControlResumeTicket(
                    session: key,
                    connectionEpoch: newEpoch,
                    expectedAuthSequence: postAttachSnap.authorizationSequence,
                    ownerToRestore: pause.ownerToRestore
                )
            }
            let enabled = await session.enableControl(
                capabilities: caps,
                expectedSession: key,
                expectedConnectionEpoch: newEpoch,
                expectedStateRevision: preEnableSnap.stateRevision
            )
            guard enabled else {
                pendingControlResumeLock.withLock { current in
                    if current?.connectionEpoch == newEpoch { current = nil }
                }
                continue
            }
            let afterEnableSnap = session.currentPermitSnapshot
            if afterEnableSnap.session == key,
               afterEnableSnap.connectionEpoch == newEpoch,
               afterEnableSnap.authorizationSequence == postAttachSnap.authorizationSequence {
                if afterEnableSnap.controlState.isReady {
                    pendingControlResumeLock.withLock { current in
                        if current?.connectionEpoch == newEpoch { current = nil }
                    }
                    if !afterEnableSnap.isInputAuthorized && afterEnableSnap.screenLockState.allowsRegularInput {
                        _ = await session.grantInputAuthorization(
                            owner: pause.ownerToRestore,
                            expectedSession: key,
                            expectedConnectionEpoch: newEpoch,
                            expectedAuthorizationSequence: postAttachSnap.authorizationSequence
                        )
                    }
                }
            } else {
                pendingControlResumeLock.withLock { current in
                    if current?.connectionEpoch == newEpoch { current = nil }
                }
            }
        }
    }

    private func handleVideoStreamInterrupted(reason: String) async {
        guard !isStopped else { return }
        cleanViewOnlyPause = nil
        pendingCleanDetach = nil
        desiredViewOnly = nil
        controlChannelPermanentlyRetired = true
        pendingControlResumeLock.withLock { $0 = nil }
        frameSlot.setOnFrameAvailable(nil)
        metadataSyncContinuation?.finish()
        metadataSyncContinuation = nil
        metadataSyncTask?.cancel()
        metadataSyncTask = nil
        await session.handleVideoInterrupted(reason: reason)
    }

    /// 优雅停止视频流、核对媒体释放状态、关闭桥接进程并回收全部资源。
    @discardableResult
    public func stop() async -> CoreDeviceStopReport {
        isStopped = true
        cleanViewOnlyPause = nil
        pendingCleanDetach = nil
        desiredViewOnly = nil
        controlChannelPermanentlyRetired = true
        pendingControlResumeLock.withLock { $0 = nil }
        videoStreamStateLock.withLock { $0.interrupted = true }
        session.detachControlConnection(allowTrustedCancel: false, reason: "已停止 CoreDevice 会话")
        frameSlot.setOnFrameAvailable(nil)
        metadataSyncContinuation?.finish()
        metadataSyncContinuation = nil
        metadataSyncTask?.cancel()
        metadataSyncTask = nil

        var activeAfterStop = 0
        var rtpPackets: UInt64 = 0
        var ausSent: UInt64 = 0

        let currentSession = await session.currentSessionKey()
        if let handle = processHandle, handle.isRunning {
            if let stopResp = try? await sendRPC(method: "stop_video", parameters: [:], sessionKey: currentSession, timeoutSeconds: 5.0) {
                activeAfterStop = Int(stopResp.payload["activeSessionsAfterStop"] ?? "0") ?? 0
                rtpPackets = UInt64(stopResp.payload["rtpPacketsReceived"] ?? "0") ?? 0
                ausSent = UInt64(stopResp.payload["accessUnitsSent"] ?? "0") ?? 0
            }
            _ = try? await sendRPC(method: "shutdown", parameters: [:], sessionKey: currentSession, timeoutSeconds: 4.0)
            handle.closeStdin()
        }

        failAllPendingRequests(with: CoreDeviceDriverError.bridgeExitedUnexpectedly(0))

        if let entryID = processEntryID {
            await supervisor.stop(entryID: entryID, forceKill: false)
            processEntryID = nil
        }
        processHandle = nil

        videoServer?.stop()
        videoServer = nil

        let decodedCount = decoder.metrics.decodedFrames
        decoder.invalidate()
        await session.disconnect(reason: "已断开 CoreDevice 连接")

        return CoreDeviceStopReport(
            activeMediaSessionsAfterStop: activeAfterStop,
            rtpPacketsReceived: rtpPackets,
            accessUnitsSent: ausSent,
            decodedFrames: decodedCount
        )
    }

    private func sendRPC(
        method: String,
        parameters: [String: String],
        sessionKey: SessionKey,
        timeoutSeconds: Double? = nil
    ) async throws -> BridgeResponseMessage {
        guard let handle = processHandle, handle.isRunning else {
            throw CoreDeviceDriverError.bridgeExitedUnexpectedly(-1)
        }

        let timeout = timeoutSeconds ?? launchOptions.requestTimeoutSeconds
        let requestID = UUID()
        let deadlineMillis = UInt64((Date().timeIntervalSince1970 + timeout) * 1000)
        let message = BridgeRequestMessage(
            requestID: requestID,
            deviceID: deviceID,
            sessionGeneration: sessionKey.generation,
            deadlineEpochMillis: deadlineMillis,
            method: method,
            parameters: parameters
        )
        let encoded = try BridgePipeCodec.encodeRequest(message)

        return try await withCheckedThrowingContinuation { continuation in
            pendingLock.withLock { map in
                map[requestID] = PendingRequest(expectedSession: sessionKey, continuation: continuation)
            }

            do {
                try handle.writeStdin(encoded)
            } catch {
                let removed = pendingLock.withLock { $0.removeValue(forKey: requestID) }
                removed?.continuation.resume(throwing: error)
                return
            }

            Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard let self else { return }
                let timedOut = self.pendingLock.withLock { $0.removeValue(forKey: requestID) }
                timedOut?.continuation.resume(throwing: CoreDeviceDriverError.bridgeRequestTimedOut(method: method))
            }
        }
    }

    private nonisolated func handleBridgeStdoutLine(_ lineData: Data) {
        // 先读取 requestID 定位挂起请求，再经 BridgePipeCodec 严格校验 version/deviceID/generation/requestID。
        guard let rawResp = try? JSONDecoder().decode(BridgeResponseMessage.self, from: lineData) else {
            return
        }
        guard let pending = pendingLock.withLock({ $0.removeValue(forKey: rawResp.requestID) }) else {
            return
        }

        do {
            let validated = try BridgePipeCodec.decodeAndValidateResponse(
                from: lineData,
                expectedRequestID: rawResp.requestID,
                expectedSession: pending.expectedSession
            )
            if validated.ok {
                pending.continuation.resume(returning: validated)
            } else {
                pending.continuation.resume(
                    throwing: CoreDeviceDriverError.bridgeRejected(
                        method: "rpc",
                        code: validated.errorCode ?? "unknown",
                        message: validated.errorMessage ?? "桥接调用失败"
                    )
                )
            }
        } catch {
            pending.continuation.resume(throwing: error)
        }
    }

    private func handleBridgeUnexpectedExit(exitCode: Int32) async {
        guard !isStopped else { return }
        cleanViewOnlyPause = nil
        controlChannelPermanentlyRetired = true
        pendingControlResumeLock.withLock { $0 = nil }
        videoStreamStateLock.withLock { $0.interrupted = true }
        session.detachControlConnection(allowTrustedCancel: false, reason: "iPhone 桥接进程异常退出（状态码 \(exitCode)）")
        failAllPendingRequests(with: CoreDeviceDriverError.bridgeExitedUnexpectedly(exitCode))
        decoder.markStreamInterrupted()
        _ = await session.invalidateSessionAndBeginReconnect(
            reason: "iPhone 桥接进程异常退出（状态码 \(exitCode)）",
            recoverable: true,
            keepVideoFrozen: true
        )
    }

    private func failAllPendingRequests(with error: Error) {
        let all = pendingLock.withLock { map -> [PendingRequest] in
            let values = Array(map.values)
            map.removeAll()
            return values
        }
        for pending in all {
            pending.continuation.resume(throwing: error)
        }
    }
}
