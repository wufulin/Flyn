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

/// 同步输入传输实现（ADR 0006）：在 DeviceInputExecutor 同步临界区内直接将版本化 NDJSON 写入桥接进程 stdin，绝不出现 await。
public final class CoreDeviceInputTransport: SynchronousInputTransport, @unchecked Sendable {
    private struct State {
        var handle: (any ManagedProcessHandle)?
        var connected: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let deadlineWindowMillis: UInt64

    public init(deadlineWindowMillis: UInt64 = 1_500) {
        self.deadlineWindowMillis = deadlineWindowMillis
    }

    public func attach(handle: any ManagedProcessHandle) {
        lock.withLock { state in
            state.handle = handle
            state.connected = handle.isRunning
        }
    }

    public func detach() {
        lock.withLock { state in
            state.handle = nil
            state.connected = false
        }
    }

    public var isConnected: Bool {
        lock.withLock { state in
            state.connected && (state.handle?.isRunning ?? false)
        }
    }

    public func send(_ command: VerifiedInputCommand) throws {
        let handle = lock.withLock { state -> (any ManagedProcessHandle)? in
            guard state.connected, let h = state.handle, h.isRunning else { return nil }
            return h
        }
        guard let handle else {
            throw CoreDeviceDriverError.bridgeRejected(method: "input", code: "disconnected", message: "桥接进程未连接")
        }

        guard let (method, params) = Self.translate(command) else {
            return
        }

        let nowMillis = UInt64(Date().timeIntervalSince1970 * 1000)
        let message = BridgeRequestMessage(
            deviceID: command.session.deviceID,
            sessionGeneration: command.session.generation,
            deadlineEpochMillis: nowMillis + deadlineWindowMillis,
            method: method,
            parameters: params
        )
        let encoded = try BridgePipeCodec.encodeRequest(message)
        try handle.writeStdin(encoded)
    }

    public static func translate(_ command: VerifiedInputCommand) -> (method: String, parameters: [String: String])? {
        func formatCoord(_ value: Double) -> String {
            String(format: "%.6f", value)
        }

        switch command.action {
        case .tap:
            guard let p = command.protocolPoint else { return nil }
            return ("tap", ["u": formatCoord(p.u), "v": formatCoord(p.v), "holdMs": "50"])
        case .touchDown:
            guard let p = command.protocolPoint else { return nil }
            return ("touch_down", ["u": formatCoord(p.u), "v": formatCoord(p.v)])
        case .touchMove:
            guard let p = command.protocolPoint else { return nil }
            return ("touch_move", ["u": formatCoord(p.u), "v": formatCoord(p.v)])
        case .touchUp:
            guard let p = command.protocolPoint else { return nil }
            return ("touch_up", ["u": formatCoord(p.u), "v": formatCoord(p.v)])
        case .touchCancel:
            return ("touch_cancel", [:])
        case .hold(_, let durationMs):
            guard let p = command.protocolPoint else { return nil }
            return ("hold", ["u": formatCoord(p.u), "v": formatCoord(p.v), "durationMs": "\(durationMs)"])
        case .home:
            return ("home", [:])
        case .back, .keyDown, .keyUp, .commitText:
            return nil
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
    private let onError: @Sendable (String) -> Void

    init(
        deviceID: UUID,
        onPacket: @escaping @Sendable (CoreDeviceVideoFramePacket) -> Void,
        onError: @escaping @Sendable (String) -> Void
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
        self.onError = onError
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
                onError("视频通道 accept 失败 (errno=\(errno))")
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
                    onError("视频帧解析失败：\(error)")
                    break
                }
            } else if bytesRead == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                let isStopped = stateLock.withLock { $0.stopped }
                if !isStopped {
                    onError("视频通道读取中断 (errno=\(errno))")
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
/// - 输入热路径经 `DeviceInputExecutor` 同步临界区 → `CoreDeviceInputTransport.send` 同步写入桥接 stdin；
/// - `isViewOnly == true` 时同时在 Swift 分发层与 Python 桥双层阻断输入。
public actor CoreDeviceDriver {
    public nonisolated let deviceID: UUID
    public nonisolated let session: DeviceSession
    public nonisolated let frameSlot: LatestFrameSlot
    public nonisolated let decoder: VideoToolboxDecoder
    public nonisolated let inputTransport: CoreDeviceInputTransport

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
    private var lastSyncedGeometry: (PixelSize, VideoOrientation)?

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
        clock: any MonotonicClock = SystemMonotonicClock()
    ) {
        let transport = CoreDeviceInputTransport()
        let session = DeviceSession(
            record: record,
            isViewOnly: isViewOnly,
            bindingRequired: !isViewOnly,
            initialCapabilities: isViewOnly ? .viewOnly(reason: "仅投屏模式已关闭控制") : Capabilities(),
            initialTier: .control,
            clock: clock,
            transport: transport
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
        self.inputTransport = transport
        self.supervisor = supervisor
        self.launchOptions = launchOptions
        self.bindingVerifier = bindingVerifier
        self.timeline = timeline
        self.clock = clock
    }

    /// 建立 CoreDevice 隧道、核对设备身份与能力，并启动 DisplayService HEVC 视频流。
    public func start(startVideo: Bool = true) async throws -> CoreDeviceConnectionReport {
        isStopped = false
        let currentSession = await session.currentSessionKey()
        let isViewOnly = session.currentSnapshot.isViewOnly

        // 1. 准备私有 AF_UNIX 视频通道（权限 0700 / 0600），并登记到 ProcessSupervisor 临时文件账本。
        let decoderRef = self.decoder
        let sessionRef = self.session
        let timelineRef = self.timeline
        let driverDeviceID = self.deviceID

        let server = try PrivateUnixVideoServer(
            deviceID: deviceID,
            onPacket: { packet in
                let packetSession = SessionKey(deviceID: driverDeviceID, generation: packet.sessionGeneration)
                guard packetSession == sessionRef.currentSnapshot.session else {
                    return
                }
                decoderRef.enqueue(
                    packet.unit,
                    for: packetSession,
                    orientation: packet.orientation.isKnown ? packet.orientation : nil
                )
            },
            onError: { message in
                timelineRef.record(
                    deviceID: driverDeviceID,
                    category: "CoreDeviceDriver",
                    level: .warning,
                    message: message
                )
            }
        )
        self.videoServer = server
        server.startAccepting()

        // 当 VideoToolbox 解出首帧或分辨率/方向变更时，异步同步一次 FrameSnapshot 元数据到 DeviceSession。
        let syncedGeoLock = OSAllocatedUnfairLock<(PixelSize, VideoOrientation)?>(initialState: nil)
        frameSlot.setOnFrameAvailable { snapshot in
            let needsSync = syncedGeoLock.withLock { current -> Bool in
                if let current, current.0 == snapshot.sourceSize && current.1 == snapshot.orientation {
                    return false
                }
                current = (snapshot.sourceSize, snapshot.orientation)
                return true
            }
            if needsSync {
                Task {
                    _ = await sessionRef.acceptFrameMetadata(
                        session: snapshot.session,
                        frameID: snapshot.frameID,
                        sourceSize: snapshot.sourceSize,
                        orientation: snapshot.orientation,
                        activeCrop: snapshot.activeCrop,
                        receivedAtNanoseconds: snapshot.receivedAtNanoseconds
                    )
                }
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

            if !isViewOnly {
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
                    inputTransport.attach(handle: spawned.handle)
                    await session.setBindingProof(proof)
                    await session.updateControl(state: indigoConnected ? .ready : .fault(reason: "Indigo HID 未连接", recoverable: true), capabilities: caps)
                case .rejected(let reason):
                    let caps = bindingVerifier.buildCapabilities(
                        route: .routeBUnifiedCoreDevice,
                        profile: profile,
                        hasVerifiedBinding: false
                    )
                    await session.updateControl(state: .awaitingBinding(reason: reason.userMessage), capabilities: caps)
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

    /// 切换仅投屏模式（先在 DeviceSession 撤销许可并清空输入队列，再通知桥接进程关闭 HID）。
    public func setViewOnly(_ viewOnly: Bool) async {
        await session.setViewOnly(viewOnly)
        if viewOnly {
            inputTransport.detach()
        } else if let handle = processHandle, handle.isRunning {
            inputTransport.attach(handle: handle)
        }
        let key = await session.currentSessionKey()
        _ = try? await sendRPC(
            method: "set_view_only",
            parameters: ["viewOnly": viewOnly ? "true" : "false"],
            sessionKey: key
        )
    }

    /// 优雅停止视频流、核对媒体释放状态、关闭桥接进程并回收全部资源。
    @discardableResult
    public func stop() async -> CoreDeviceStopReport {
        isStopped = true
        inputTransport.detach()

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
        inputTransport.detach()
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
