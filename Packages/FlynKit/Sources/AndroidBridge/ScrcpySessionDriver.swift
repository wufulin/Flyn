import Darwin
import DeviceCore
import Foundation
import Media
import os

public enum ScrcpyDriverError: Error, Sendable, Equatable {
    case adbUnavailable(String)
    case scrcpyServerUnavailable(String)
    case adbCommandFailed(step: String, detail: String)
    case listenerSetupFailed(String)
    case socketAcceptTimedOut(channel: String)
    case protocolFailure(String)
}

/// 启动 scrcpy 5.0.1 真实会话的配置（每台 Android 独立）。
public struct ScrcpySessionConfiguration: Sendable, Equatable {
    public let adbPath: String
    public let scrcpyServerPath: String
    public let serverVersion: String
    public let remoteServerPath: String
    public let videoCodec: VideoCodecKind
    public let maxSize: Int
    public let maxFPS: Int
    public let videoBitRate: Int
    public let acceptTimeoutSeconds: Double

    public init(
        adbPath: String,
        scrcpyServerPath: String,
        serverVersion: String = ScrcpyProtocol.supportedServerVersion,
        remoteServerPath: String = "/data/local/tmp/flyn-scrcpy-server.jar",
        videoCodec: VideoCodecKind = .h264,
        maxSize: Int = 1920,
        maxFPS: Int = 60,
        videoBitRate: Int = 8_000_000,
        acceptTimeoutSeconds: Double = 10.0
    ) {
        self.adbPath = adbPath
        self.scrcpyServerPath = scrcpyServerPath
        self.serverVersion = serverVersion
        self.remoteServerPath = remoteServerPath
        self.videoCodec = videoCodec
        self.maxSize = max(0, maxSize)
        self.maxFPS = max(1, maxFPS)
        self.videoBitRate = max(500_000, videoBitRate)
        self.acceptTimeoutSeconds = max(2.0, acceptTimeoutSeconds)
    }
}

/// 同步 scrcpy 控制传输层（ADR 0006）：在 DeviceInputExecutor 同步临界区内直接向控制 TCP 套接字写入编码帧，绝不出现 await。
public final class ScrcpyInputTransport: SynchronousInputTransport, @unchecked Sendable {
    private let fdLock = OSAllocatedUnfairLock<Int32>(initialState: -1)

    public init() {}

    public func attach(fileDescriptor: Int32) {
        fdLock.withLock { $0 = fileDescriptor }
    }

    public func detach() {
        fdLock.withLock { $0 = -1 }
    }

    public var isConnected: Bool {
        fdLock.withLock { $0 >= 0 }
    }

    public func send(_ command: VerifiedInputCommand) throws {
        let fd = fdLock.withLock { $0 }
        guard fd >= 0 else {
            throw ScrcpyDriverError.protocolFailure("scrcpy 控制通道未连接")
        }
        let packets = ScrcpyControlEncoder.encode(command: command)
        for packet in packets {
            try Self.writeAll(fd: fd, data: packet)
        }
    }

    private static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var totalSent = 0
            while totalSent < data.count {
                let written = Darwin.send(fd, base.advanced(by: totalSent), data.count - totalSent, 0)
                if written > 0 {
                    totalSent += written
                } else if errno == EINTR {
                    continue
                } else {
                    throw ScrcpyDriverError.protocolFailure("scrcpy 控制写入失败 (errno=\(errno))")
                }
            }
        }
    }
}

/// 仅在本机回环地址 `127.0.0.1` 监听的 scrcpy 反向隧道接收器。
final class LoopbackScrcpyListener: @unchecked Sendable {
    let listenFD: Int32
    let port: UInt16
    private let closedLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ScrcpyDriverError.listenerSetupFailed("socket() failed: errno=\(errno)")
        }

        var reuse: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0 // 由内核分配临时空闲端口
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let err = errno
            Darwin.close(fd)
            throw ScrcpyDriverError.listenerSetupFailed("bind() failed: errno=\(err)")
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &len)
            }
        }
        guard gotName == 0 else {
            let err = errno
            Darwin.close(fd)
            throw ScrcpyDriverError.listenerSetupFailed("getsockname() failed: errno=\(err)")
        }

        guard Darwin.listen(fd, 4) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw ScrcpyDriverError.listenerSetupFailed("listen() failed: errno=\(err)")
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)
    }

    func acceptConnection(timeoutSeconds: Double) throws -> Int32 {
        var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
        let timeoutMs = Int32(max(100, timeoutSeconds * 1000))
        let ready = Darwin.poll(&pfd, 1, timeoutMs)
        if ready == 0 {
            throw ScrcpyDriverError.socketAcceptTimedOut(channel: "scrcpy-reverse")
        }
        if ready < 0 {
            throw ScrcpyDriverError.listenerSetupFailed("poll() failed: errno=\(errno)")
        }

        var clientAddr = sockaddr_in()
        var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.accept(listenFD, sockPtr, &clientLen)
            }
        }
        guard clientFD >= 0 else {
            throw ScrcpyDriverError.listenerSetupFailed("accept() failed: errno=\(errno)")
        }

        var noDelay: Int32 = 1
        _ = Darwin.setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))
        return clientFD
    }

    func close() {
        let shouldClose = closedLock.withLock { closed -> Bool in
            if closed { return false }
            closed = true
            return true
        }
        if shouldClose {
            _ = Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
        }
    }

    deinit {
        close()
    }
}

/// 抽象 ADB 命令执行器，支持真实 `adb` 与离线单测 mock。
public protocol AdbCommandExecuting: Sendable {
    func run(adbPath: String, arguments: [String]) async throws -> (status: Int32, stdout: String, stderr: String)
}

public struct ProcessAdbCommandExecutor: AdbCommandExecuting {
    public init() {}

    public func run(adbPath: String, arguments: [String]) async throws -> (status: Int32, stdout: String, stderr: String) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: adbPath)
                proc.arguments = arguments
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                do {
                    try proc.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                continuation.resume(
                    returning: (
                        proc.terminationStatus,
                        String(decoding: outData, as: UTF8.self),
                        String(decoding: errData, as: UTF8.self)
                    )
                )
            }
        }
    }
}

/// Android scrcpy 会话启动摘要。
public struct ScrcpyStartReport: Sendable, Equatable {
    public let session: SessionKey
    public let socketName: String
    public let localPort: UInt16
    public let serverDeviceName: String
    public let codec: VideoCodecKind
    public let initialVideoSize: PixelSize
    public let controlConnected: Bool
    public let isViewOnly: Bool
}

/// Android scrcpy 停止清理报告。
public struct ScrcpyStopReport: Sendable, Equatable {
    public let reverseRemoved: Bool
    public let decodedFrames: UInt64
    public let decodeErrors: UInt64
}

/// 单台真实 Android 设备的 scrcpy 5.0.1 驱动。
///
/// 关键架构边界：
/// - 每台设备显式指定 `-s <serial>`，使用随机会话 ID `scid` 与独立回环端口；
/// - 绝不执行全局 `adb kill-server` 或 `adb reverse --remove-all`，退出时仅清理本会话创建的 `localabstract:scrcpy_<scid>` 反向转发；
/// - `scrcpy-server` 仅推送至设备临时目录并由 `ProcessSupervisor` 启动监管，不在手机永久安装 App；
/// - 视频热路径在专用串行队列解析 `ScrcpyStreamDemuxer` → `VideoToolboxDecoder` → `LatestFrameSlot`，不经过 actor；
/// - 仅投屏模式同时以 `control=false` 启动服务端并在 Swift `DeviceInputExecutor` 分发层阻断输入。
public actor ScrcpySessionDriver {
    public nonisolated let deviceID: UUID
    public nonisolated let session: DeviceSession
    public nonisolated let frameSlot: LatestFrameSlot
    public nonisolated let decoder: VideoToolboxDecoder
    public nonisolated let inputTransport: ScrcpyInputTransport

    private let identity: DeviceIdentityToken
    private let configuration: ScrcpySessionConfiguration
    private let supervisor: ProcessSupervisor
    private let adbExecutor: any AdbCommandExecuting
    private let adbMonitor: AdbServerMonitor?
    private let timeline: EventTimeline
    private let clock: any MonotonicClock

    private var processEntryID: UUID?
    private var activeSocketName: String?
    private var listener: LoopbackScrcpyListener?
    private var videoFD: Int32 = -1
    private var controlFD: Int32 = -1
    private var isStopped: Bool = false

    private let videoIOQueue: DispatchQueue
    private let controlDrainQueue: DispatchQueue

    public init(
        record: DeviceRecord,
        identity: DeviceIdentityToken,
        isViewOnly: Bool,
        configuration: ScrcpySessionConfiguration,
        supervisor: ProcessSupervisor,
        adbExecutor: any AdbCommandExecuting = ProcessAdbCommandExecutor(),
        adbMonitor: AdbServerMonitor? = nil,
        timeline: EventTimeline = EventTimeline(),
        clock: any MonotonicClock = SystemMonotonicClock()
    ) {
        let transport = ScrcpyInputTransport()
        let initialCaps: Capabilities = isViewOnly
            ? .viewOnly(reason: "仅投屏模式已关闭 Android 控制")
            : .touchOnly(
                keyboardReason: "Android UHID 键盘待 W7 验证",
                textReason: "Android 中文与组合文本输入待 P3 验收"
            )
        let session = DeviceSession(
            record: record,
            isViewOnly: isViewOnly,
            bindingRequired: false,
            initialCapabilities: initialCaps,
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
        self.configuration = configuration
        self.supervisor = supervisor
        self.adbExecutor = adbExecutor
        self.adbMonitor = adbMonitor
        self.timeline = timeline
        self.clock = clock
        self.videoIOQueue = DispatchQueue(label: "com.flyn.android.video.\(record.id.uuidString)", qos: .userInteractive)
        self.controlDrainQueue = DispatchQueue(label: "com.flyn.android.control.\(record.id.uuidString)", qos: .utility)
    }

    /// 推送 `scrcpy-server`、建立独立反向隧道、启动服务端并接通视频与控制连接。
    public func start() async throws -> ScrcpyStartReport {
        try ScrcpyStreamDemuxer.validateServerVersion(configuration.serverVersion)
        isStopped = false

        let currentSession = await session.currentSessionKey()
        let isViewOnly = session.currentSnapshot.isViewOnly
        let serial = identity.unsafeRawValue

        // 1. 推送匹配版本的 scrcpy-server 到目标设备临时目录。
        let pushResult = try await adbExecutor.run(
            adbPath: configuration.adbPath,
            arguments: ["-s", serial, "push", configuration.scrcpyServerPath, configuration.remoteServerPath]
        )
        guard pushResult.status == 0 else {
            throw ScrcpyDriverError.adbCommandFailed(step: "push scrcpy-server", detail: pushResult.stderr)
        }

        // 2. 在本机回环地址 127.0.0.1 分配临时端口并创建本会话专属 reverse 规则。
        let loopbackListener = try LoopbackScrcpyListener()
        self.listener = loopbackListener

        let scid = UInt32.random(in: 1...0x7FFF_FFFF)
        let scidHex = String(format: "%08x", scid)
        let socketName = "scrcpy_\(scidHex)"
        let reverseSpec = "localabstract:\(socketName)"
        let tcpSpec = "tcp:\(loopbackListener.port)"

        let reverseResult = try await adbExecutor.run(
            adbPath: configuration.adbPath,
            arguments: ["-s", serial, "reverse", reverseSpec, tcpSpec]
        )
        guard reverseResult.status == 0 else {
            loopbackListener.close()
            self.listener = nil
            throw ScrcpyDriverError.adbCommandFailed(step: "adb reverse", detail: reverseResult.stderr)
        }
        self.activeSocketName = socketName

        do {
            // 3. 经 ProcessSupervisor 启动手机端 scrcpy-server（首版关闭音频，仅投屏时关闭控制）。
            let codecArg = configuration.videoCodec == .hevc ? "h265" : "h264"
            let serverArgs = [
                "CLASSPATH=\(configuration.remoteServerPath)",
                "app_process", "/", "com.genymobile.scrcpy.Server",
                configuration.serverVersion,
                "scid=\(scidHex)",
                "log_level=info",
                "video=true",
                "audio=false",
                "control=\(isViewOnly ? "false" : "true")",
                "video_codec=\(codecArg)",
                "video_bit_rate=\(configuration.videoBitRate)",
                "max_size=\(configuration.maxSize)",
                "max_fps=\(configuration.maxFPS)",
                "send_device_meta=true",
                "send_frame_meta=true",
                "send_stream_meta=true",
                "cleanup=true"
            ].joined(separator: " ")

            let launchSpec = ProcessLaunchSpec(
                role: .androidScrcpy,
                deviceID: deviceID,
                sessionGeneration: currentSession.generation,
                executablePath: configuration.adbPath,
                arguments: ["-s", serial, "shell", serverArgs],
                localPorts: [loopbackListener.port],
                adbForwardSpecs: [reverseSpec]
            )

            let spawned = try await supervisor.spawnWithHandle(
                launchSpec,
                onUnexpectedExit: { [weak self] _, exitCode in
                    Task {
                        await self?.handleServerUnexpectedExit(exitCode: exitCode)
                    }
                }
            )
            self.processEntryID = spawned.entry.id

            // 4. 按协议顺序接收视频连接与双向控制连接。
            let acceptTimeout = configuration.acceptTimeoutSeconds
            let vFD = try await acceptOnBackground(listener: loopbackListener, timeout: acceptTimeout)
            self.videoFD = vFD

            var cFD: Int32 = -1
            if !isViewOnly {
                cFD = try await acceptOnBackground(listener: loopbackListener, timeout: acceptTimeout)
                self.controlFD = cFD
                inputTransport.attach(fileDescriptor: cFD)
                startControlDrainLoop(fd: cFD)
            }

            // 已接受必需连接后即可关闭监听套接字，不再接受其他本机连接。
            loopbackListener.close()
            self.listener = nil

            // 5. 同步等待读取首部（64B 设备名 + 4B codec + 12B 初始会话分辨率），再转入持续后台解码循环。
            let header = try await startVideoStreamAndAwaitHeader(
                fd: vFD,
                sessionKey: currentSession,
                timeoutSeconds: acceptTimeout
            )

            if let adbMonitor {
                await adbMonitor.registerAndroidSession(session)
            }

            // 同步首帧元数据到 DeviceSession（后续旋转或分辨率变化也自动同步）。
            _ = await session.acceptFrameMetadata(
                session: currentSession,
                frameID: 0,
                sourceSize: header.initialSize,
                orientation: .portrait0
            )
            if !isViewOnly {
                let caps = Capabilities.touchOnly(
                    keyboardReason: "Android UHID 键盘待 W7 验证",
                    textReason: "Android 中文与组合文本输入待 P3 验收"
                )
                await session.updateControl(state: .ready, capabilities: caps)
            }

            return ScrcpyStartReport(
                session: currentSession,
                socketName: socketName,
                localPort: loopbackListener.port,
                serverDeviceName: header.deviceName,
                codec: header.codec,
                initialVideoSize: header.initialSize,
                controlConnected: cFD >= 0,
                isViewOnly: isViewOnly
            )
        } catch {
            _ = await stop()
            throw error
        }
    }

    /// 切换仅投屏（先更新许可并阻断输入，再解绑控制传输）。
    public func setViewOnly(_ viewOnly: Bool) async {
        await session.setViewOnly(viewOnly)
        if viewOnly {
            inputTransport.detach()
        } else if controlFD >= 0 {
            inputTransport.attach(fileDescriptor: controlFD)
            await session.updateControl(
                state: .ready,
                capabilities: .touchOnly(
                    keyboardReason: "Android UHID 键盘待 W7 验证",
                    textReason: "Android 中文与组合文本输入待 P3 验收"
                )
            )
        }
    }

    /// 优雅停止会话：关闭套接字、停止手机端进程并仅移除本会话创建的 `adb reverse`。
    @discardableResult
    public func stop() async -> ScrcpyStopReport {
        isStopped = true
        inputTransport.detach()

        if let adbMonitor {
            await adbMonitor.unregisterAndroidSession(deviceID: deviceID)
        }

        if videoFD >= 0 {
            _ = Darwin.shutdown(videoFD, SHUT_RDWR)
            Darwin.close(videoFD)
            videoFD = -1
        }
        if controlFD >= 0 {
            _ = Darwin.shutdown(controlFD, SHUT_RDWR)
            Darwin.close(controlFD)
            controlFD = -1
        }
        listener?.close()
        listener = nil

        if let entryID = processEntryID {
            await supervisor.stop(entryID: entryID, forceKill: false)
            processEntryID = nil
        }

        var reverseRemoved = false
        if let socketName = activeSocketName {
            activeSocketName = nil
            let spec = "localabstract:\(socketName)"
            if let res = try? await adbExecutor.run(
                adbPath: configuration.adbPath,
                arguments: ["-s", identity.unsafeRawValue, "reverse", "--remove", spec]
            ) {
                reverseRemoved = (res.status == 0)
            }
        }

        let metrics = decoder.metrics
        decoder.invalidate()
        await session.disconnect(reason: "已断开 Android scrcpy 会话")

        return ScrcpyStopReport(
            reverseRemoved: reverseRemoved,
            decodedFrames: metrics.decodedFrames,
            decodeErrors: metrics.decodeErrors
        )
    }

    private func acceptOnBackground(listener: LoopbackScrcpyListener, timeout: Double) async throws -> Int32 {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let fd = try listener.acceptConnection(timeoutSeconds: timeout)
                    continuation.resume(returning: fd)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func startVideoStreamAndAwaitHeader(
        fd: Int32,
        sessionKey: SessionKey,
        timeoutSeconds: Double
    ) async throws -> ScrcpyStreamHeader {
        let decoderRef = self.decoder
        let sessionRef = self.session
        let slotRef = self.frameSlot
        let timelineRef = self.timeline
        let devID = self.deviceID
        let queue = self.videoIOQueue

        // VideoToolbox 解出真实像素尺寸变化时同步更新 DeviceSession 元数据。
        let syncedSizeLock = OSAllocatedUnfairLock<PixelSize?>(initialState: nil)
        slotRef.setOnFrameAvailable { snapshot in
            let shouldSync = syncedSizeLock.withLock { current -> Bool in
                if current == snapshot.sourceSize { return false }
                current = snapshot.sourceSize
                return true
            }
            if shouldSync {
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

        return try await withCheckedThrowingContinuation { continuation in
            let headerContLock = OSAllocatedUnfairLock<CheckedContinuation<ScrcpyStreamHeader, Error>?>(initialState: continuation)

            // 超时保护：若服务端未在限时内发送视频流头，立即返回错误。
            Task {
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                if let pending = headerContLock.withLock({ c -> CheckedContinuation<ScrcpyStreamHeader, Error>? in
                    let prev = c; c = nil; return prev
                }) {
                    pending.resume(throwing: ScrcpyDriverError.socketAcceptTimedOut(channel: "video-header"))
                }
            }

            queue.async {
                var demuxer = ScrcpyStreamDemuxer()
                var readBuf = [UInt8](repeating: 0, count: 65536)

                while true {
                    let n = readBuf.withUnsafeMutableBytes { buf in
                        Darwin.recv(fd, buf.baseAddress, buf.count, 0)
                    }
                    if n > 0 {
                        let chunk = Data(readBuf[0..<n])
                        do {
                            let events = try demuxer.feed(chunk)
                            for event in events {
                                switch event {
                                case .header(let header):
                                    if let pending = headerContLock.withLock({ c -> CheckedContinuation<ScrcpyStreamHeader, Error>? in
                                        let prev = c; c = nil; return prev
                                    }) {
                                        pending.resume(returning: header)
                                    }
                                case .sessionSizeChanged(let newSize, _):
                                    Task {
                                        let activeKey = await sessionRef.currentSessionKey()
                                        _ = await sessionRef.acceptFrameMetadata(
                                            session: activeKey,
                                            frameID: (sessionRef.currentSnapshot.latestFrame?.frameID ?? 0) + 1,
                                            sourceSize: newSize,
                                            orientation: .portrait0
                                        )
                                    }
                                case .unit(let unit):
                                    let activeKey = sessionRef.currentSnapshot.session
                                    if activeKey == sessionKey {
                                        decoderRef.enqueue(unit, for: activeKey)
                                    }
                                }
                            }
                        } catch {
                            if let pending = headerContLock.withLock({ c -> CheckedContinuation<ScrcpyStreamHeader, Error>? in
                                let prev = c; c = nil; return prev
                            }) {
                                pending.resume(throwing: error)
                            }
                            timelineRef.record(
                                deviceID: devID,
                                sessionGeneration: sessionKey.generation,
                                category: "ScrcpySessionDriver",
                                level: .error,
                                message: "scrcpy 视频流解析异常：\(error)"
                            )
                            break
                        }
                    } else if n == 0 {
                        break
                    } else if errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }

                if let pending = headerContLock.withLock({ c -> CheckedContinuation<ScrcpyStreamHeader, Error>? in
                    let prev = c; c = nil; return prev
                }) {
                    pending.resume(throwing: ScrcpyDriverError.protocolFailure("视频流在收到首部前断开"))
                }
            }
        }
    }

    /// 持续排空控制回包（设备剪贴板与确认包），不阻塞服务端发送缓冲，也不记录剪贴板原文。
    private func startControlDrainLoop(fd: Int32) {
        controlDrainQueue.async {
            var discard = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = discard.withUnsafeMutableBytes { buf in
                    Darwin.recv(fd, buf.baseAddress, buf.count, 0)
                }
                if n > 0 { continue }
                if n < 0 && errno == EINTR { continue }
                break
            }
        }
    }

    private func handleServerUnexpectedExit(exitCode: Int32) async {
        guard !isStopped else { return }
        inputTransport.detach()
        decoder.markStreamInterrupted()
        _ = await session.invalidateSessionAndBeginReconnect(
            reason: "scrcpy-server 异常退出（状态码 \(exitCode)）",
            recoverable: true,
            keepVideoFrozen: true
        )
    }
}
