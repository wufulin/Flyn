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
    public let usePerSessionRemotePath: Bool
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
        usePerSessionRemotePath: Bool = true,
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
        self.usePerSessionRemotePath = usePerSessionRemotePath
        self.videoCodec = videoCodec
        self.maxSize = max(0, maxSize)
        self.maxFPS = max(1, maxFPS)
        self.videoBitRate = max(500_000, videoBitRate)
        self.acceptTimeoutSeconds = max(2.0, acceptTimeoutSeconds)
    }

    /// 校验远端临时路径（严格限定在 `/data/local/tmp/` 目录内，仅允许安全 POSIX 字符，禁止目录穿越、空段与 shell 元字符）。
    public static func validateRemoteServerPath(_ path: String) throws {
        guard path.hasPrefix("/data/local/tmp/"),
              !path.hasSuffix("/"),
              !path.contains("//"),
              path.allSatisfy({ ch in
                  ch.isASCII && (ch.isLetter || ch.isNumber || ch == "/" || ch == "." || ch == "_" || ch == "-")
              }) else {
            throw ScrcpyDriverError.protocolFailure("非法远端 scrcpy-server 路径")
        }
        let segments = path.split(separator: "/")
        guard segments.count >= 4,
              segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ScrcpyDriverError.protocolFailure("非法远端 scrcpy-server 路径")
        }
    }

    /// 按会话 `scidHex` 生成互不冲突的远端临时 jar 路径，避免快速连续重连时旧会话 `cleanup=true`
    /// 的亚秒级异步 unlink 尾延迟竞态删除新会话刚推送的临时 jar。
    public func resolvedRemoteServerPath(forScidHex scidHex: String) throws -> String {
        try Self.validateRemoteServerPath(remoteServerPath)
        guard usePerSessionRemotePath else {
            return remoteServerPath
        }
        guard scidHex.count == 8,
              scidHex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw ScrcpyDriverError.protocolFailure("非法 scidHex: \(scidHex)")
        }
        let nsPath = remoteServerPath as NSString
        let ext = nsPath.pathExtension
        if ext.isEmpty {
            return "\(remoteServerPath)-\(scidHex)"
        }
        let stem = nsPath.deletingPathExtension
        return "\(stem)-\(scidHex).\(ext)"
    }
}

/// 不可重绑定的同步 scrcpy 控制连接（ADR 0006）：
/// - 单次有效，`close()` 或任意写入失败后永久关闭不可重开，绝不对外暴露可写引用；
/// - 每次 `write(_:capability:)` 必须先通过 `capability.authorizeSingleWrite(on: self, payload: payload)` 原子核验；
/// - 区分 0 字节写入失败（`.notSent`）与部分/跨包写入中断（`.deliveryUnknown`），并配置 `SO_NOSIGPIPE` 与 `SO_SNDTIMEO` 有界发送超时；
/// - 仅借用由 `ScrcpySessionDriver` 托管的 `controlFD`，不在 `close()` 内调用 `Darwin.close(fd)`；驱动在 `stop()` 中须先 `detachControlConnection` 再关闭底层套接字。
internal final class ScrcpyControlConnection: ControlConnection, @unchecked Sendable {
    private struct State {
        var fd: Int32
        var open: Bool
    }

    public let connectionID: UUID
    private let lock: OSAllocatedUnfairLock<State>
    private let sendImpl: @Sendable (Int32, UnsafeRawPointer, Int) -> Int

    internal init(
        fileDescriptor: Int32,
        connectionID: UUID = UUID(),
        sendTimeoutMilliseconds: Int32 = 200,
        sendImpl: @escaping @Sendable (Int32, UnsafeRawPointer, Int) -> Int = { fd, ptr, len in
            Darwin.send(fd, ptr, len, 0)
        }
    ) {
        self.connectionID = connectionID
        self.sendImpl = sendImpl
        let validFD = fileDescriptor >= 0
        if validFD {
            var noSigPipe: Int32 = 1
            _ = Darwin.setsockopt(fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            let clampedMs = max(1, sendTimeoutMilliseconds)
            var sendTimeout = timeval(
                tv_sec: Int(clampedMs / 1000),
                tv_usec: __darwin_suseconds_t((clampedMs % 1000) * 1000)
            )
            _ = Darwin.setsockopt(fileDescriptor, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))
        }
        self.lock = OSAllocatedUnfairLock(initialState: State(fd: validFD ? fileDescriptor : -1, open: validFD))
    }

    public var isOpen: Bool {
        lock.withLock { $0.open && $0.fd >= 0 }
    }

    public func close() {
        lock.withLock { state in
            state.open = false
            state.fd = -1
        }
    }

    public func write(_ payload: InputCommandPayload, capability: CommitWriteCapability) -> ControlWriteOutcome {
        guard capability.authorizeSingleWrite(on: self, payload: payload) else {
            return .notSent(reason: "写入能力凭据无效、已过期、已消费或与连接/负载不匹配")
        }
        let packets = ScrcpyControlEncoder.encode(payload: payload)
        guard !packets.isEmpty else {
            return .notSent(reason: "scrcpy 控制通道不支持该输入动作")
        }

        return lock.withLock { state in
            guard state.open && state.fd >= 0 else {
                state.open = false
                state.fd = -1
                return .notSent(reason: "scrcpy 控制通道未连接或已关闭")
            }
            let fd = state.fd
            var totalBytesWritten = 0
            for packet in packets {
                let outcome = Self.writePacket(
                    fd: fd,
                    data: packet,
                    totalBytesWritten: &totalBytesWritten,
                    sendImpl: sendImpl
                )
                if let failure = outcome {
                    state.open = false
                    state.fd = -1
                    return failure
                }
            }
            return .committed
        }
    }

    private static func writePacket(
        fd: Int32,
        data: Data,
        totalBytesWritten: inout Int,
        sendImpl: @Sendable (Int32, UnsafeRawPointer, Int) -> Int
    ) -> ControlWriteOutcome? {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return nil }
            var packetSent = 0
            while packetSent < data.count {
                let written = sendImpl(fd, base.advanced(by: packetSent), data.count - packetSent)
                if written > 0 {
                    packetSent += written
                    totalBytesWritten += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    let err = errno
                    if totalBytesWritten == 0 {
                        return .notSent(reason: "scrcpy 控制写入失败 (errno=\(err))")
                    }
                    return .deliveryUnknown(reason: "scrcpy 控制写入中途失败（已写入 \(totalBytesWritten) 字节，errno=\(err)）")
                }
            }
            return nil
        }
    }
}

/// 仅在本机回环地址 `127.0.0.1` 监听的 scrcpy 反向隧道接收器（使用自唤醒管道安全中止 `poll`，杜绝 FD 复用竞态与 macOS `ENOTCONN` 挂起）。
final class LoopbackScrcpyListener: @unchecked Sendable {
    let listenFD: Int32
    let port: UInt16
    private let wakeupReadFD: Int32
    private let wakeupWriteFD: Int32
    private let fdStateLock = OSAllocatedUnfairLock<(closed: Bool, activeAccepts: Int)>(initialState: (false, 0))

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

        var pipeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipeFDs) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw ScrcpyDriverError.listenerSetupFailed("pipe() failed: errno=\(err)")
        }
        for pfd in pipeFDs {
            let flags = Darwin.fcntl(pfd, F_GETFL)
            if flags >= 0 {
                _ = Darwin.fcntl(pfd, F_SETFL, flags | O_NONBLOCK)
            }
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)
        self.wakeupReadFD = pipeFDs[0]
        self.wakeupWriteFD = pipeFDs[1]
    }

    func acceptConnection(timeoutSeconds: Double) throws -> Int32 {
        let entered = fdStateLock.withLock { state -> Bool in
            if state.closed { return false }
            state.activeAccepts += 1
            return true
        }
        guard entered else {
            throw ScrcpyDriverError.listenerSetupFailed("listener already closed")
        }
        defer {
            let shouldCloseAll = fdStateLock.withLock { state -> Bool in
                state.activeAccepts -= 1
                return state.closed && state.activeAccepts == 0
            }
            if shouldCloseAll {
                closeAllFDs()
            }
        }

        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(0.1, timeoutSeconds) * 1_000_000_000)
        while true {
            if fdStateLock.withLock({ $0.closed }) {
                throw ScrcpyDriverError.listenerSetupFailed("listener closed during accept")
            }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if nowNs >= deadlineNs {
                throw ScrcpyDriverError.socketAcceptTimedOut(channel: "scrcpy-reverse")
            }
            let remainingMs = Int32(max(1, min(Int64(Int32.max), Int64((deadlineNs - nowNs) / 1_000_000))))
            var pfds = [
                pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeupReadFD, events: Int16(POLLIN), revents: 0)
            ]
            let ready = pfds.withUnsafeMutableBufferPointer { buf in
                Darwin.poll(buf.baseAddress, nfds_t(buf.count), remainingMs)
            }
            if ready == 0 {
                throw ScrcpyDriverError.socketAcceptTimedOut(channel: "scrcpy-reverse")
            }
            if ready < 0 {
                if errno == EINTR { continue }
                throw ScrcpyDriverError.listenerSetupFailed("poll() failed: errno=\(errno)")
            }
            if pfds[1].revents != 0 || fdStateLock.withLock({ $0.closed }) {
                throw ScrcpyDriverError.listenerSetupFailed("listener closed during accept")
            }
            if (pfds[0].revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                throw ScrcpyDriverError.listenerSetupFailed("poll() listener closed (revents=\(pfds[0].revents))")
            }
            if (pfds[0].revents & Int16(POLLIN)) != 0 {
                break
            }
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
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var sendTimeout = timeval(tv_sec: 0, tv_usec: 200_000)
        _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))
        return clientFD
    }

    func close() {
        let shouldCloseAll = fdStateLock.withLock { state -> Bool in
            if state.closed { return false }
            state.closed = true
            // 在持锁期间写入自唤醒管道，保证 wakeupWriteFD 必然有效且毫秒级唤醒 poll()。
            var byte: UInt8 = 1
            _ = Darwin.write(wakeupWriteFD, &byte, 1)
            return state.activeAccepts == 0
        }
        if shouldCloseAll {
            closeAllFDs()
        }
    }

    private func closeAllFDs() {
        Darwin.close(listenFD)
        Darwin.close(wakeupReadFD)
        Darwin.close(wakeupWriteFD)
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
    public let remoteServerPath: String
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
    public let remoteServerCleaned: Bool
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

    /// 只读连接状态投影（禁止对外暴露可写 `ControlConnection` 引用，所有写入须经 `DevicePermitStateMachine` 一次性令牌提交）。
    public nonisolated var isControlConnected: Bool {
        session.currentPermitSnapshot.activeConnectionID != nil
    }

    private let identity: DeviceIdentityToken
    private let configuration: ScrcpySessionConfiguration
    private let supervisor: ProcessSupervisor
    private let adbExecutor: any AdbCommandExecuting
    private let adbMonitor: AdbServerMonitor?
    private let timeline: EventTimeline
    private let clock: any MonotonicClock

    private var processEntryID: UUID?
    private var activeSocketName: String?
    private var activeRemoteServerPath: String?
    private var didLaunchServerProcess: Bool = false
    private var listener: LoopbackScrcpyListener?
    private var videoFD: Int32 = -1
    private var controlFD: Int32 = -1
    private var videoLoopStarted: Bool = false
    private var controlLoopStarted: Bool = false
    private var isStarting: Bool = false
    private var isStopped: Bool = false
    private var isHeaderDelivered: Bool = false
    private var hasInvalidatedDecoder: Bool = false
    private var hasHandledUnexpectedInterruption: Bool = false
    private var isApplyingViewOnly: Bool = false
    private var desiredViewOnly: Bool?
    private var viewOnlyWaiters: [CheckedContinuation<Void, Never>] = []
    private var pendingInterruptionReason: String?
    private var activeRunID: UUID?
    private var metadataSyncContinuation: AsyncStream<GeometryMetadataUpdate>.Continuation?
    private var metadataSyncTask: Task<Void, Never>?

    private struct GeometryMetadataUpdate: Sendable {
        let session: SessionKey
        let frameID: UInt64
        let sourceSize: PixelSize
        let orientation: VideoOrientation
        let activeCrop: NormalizedRect
        let receivedAtNanoseconds: UInt64?
    }

    private struct GeometrySyncState: Sendable {
        var expectedStreamSize: PixelSize?
        var lastSyncedSize: PixelSize?
        var nextMetadataFrameID: UInt64 = 1
    }

    private let activeStreamSessionLock: OSAllocatedUnfairLock<(runID: UUID?, sessionKey: SessionKey)>
    private let geometrySyncLock = OSAllocatedUnfairLock<GeometrySyncState>(initialState: GeometrySyncState())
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
        clock: any MonotonicClock = SystemMonotonicClock(),
        initialScreenLockState: ScreenLockState = .defaultUnknown
    ) {
        let initialCaps: Capabilities = isViewOnly
            ? .viewOnly(reason: "仅投屏模式已关闭 Android 控制")
            : Self.androidControlCapabilities()
        let session = DeviceSession(
            record: record,
            isViewOnly: isViewOnly,
            bindingRequired: false,
            authorizationPolicy: .authorizedUntilRevoked,
            initialCapabilities: initialCaps,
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
        self.configuration = configuration
        self.supervisor = supervisor
        self.adbExecutor = adbExecutor
        self.adbMonitor = adbMonitor
        self.timeline = timeline
        self.clock = clock
        self.activeStreamSessionLock = OSAllocatedUnfairLock(initialState: (nil, initialKey))
        self.videoIOQueue = DispatchQueue(label: "com.flyn.android.video.\(record.id.uuidString)", qos: .userInteractive)
        self.controlDrainQueue = DispatchQueue(label: "com.flyn.android.control.\(record.id.uuidString)", qos: .utility)
    }

    private nonisolated static func androidControlCapabilities() -> Capabilities {
        .androidTouchOnly(
            keyboardReason: "Android UHID 键盘待 W7 验证",
            textReason: "Android 中文与组合文本输入待 P3 验收"
        )
    }

    /// 推送 `scrcpy-server`、建立独立反向隧道、启动服务端并接通视频与控制连接。
    public func start() async throws -> ScrcpyStartReport {
        try ScrcpyStreamDemuxer.validateServerVersion(configuration.serverVersion)
        guard !isStarting, activeRunID == nil, !hasInvalidatedDecoder else {
            throw ScrcpyDriverError.protocolFailure("scrcpy 会话已在运行或已销毁，不支持重复启动")
        }

        let scid = UInt32.random(in: 1...0x7FFF_FFFF)
        let scidHex = String(format: "%08x", scid)
        let sessionRemotePath = try configuration.resolvedRemoteServerPath(forScidHex: scidHex)

        isStarting = true
        defer { isStarting = false }

        let runID = UUID()
        // 同步读取同一份快照并在零 await 临界段内原子初始化 runID 与 trackedKey，
        // 消除启动期并发 setViewOnly 导致的代次倒退覆写。
        let initialSnapshot = session.currentSnapshot
        let currentSession = initialSnapshot.session
        let isViewOnly = initialSnapshot.isViewOnly

        activeRunID = runID
        isStopped = false
        didLaunchServerProcess = false
        isHeaderDelivered = false
        videoLoopStarted = false
        controlLoopStarted = false
        hasHandledUnexpectedInterruption = false
        pendingInterruptionReason = nil
        activeStreamSessionLock.withLock { $0 = (runID, currentSession) }
        geometrySyncLock.withLock { $0 = GeometrySyncState() }
        // 若 start() 之前已通过 setViewOnly(true) 等路径推进过代次，同步对齐解码器代次防止永久拒帧。
        decoder.reset(for: currentSession)

        let serial = identity.unsafeRawValue

        do {
            // 1. 推送匹配版本的 scrcpy-server 到目标设备临时目录（默认按会话 scid 区分文件名，消除快速重连 cleanup 尾延迟竞态）。
            let pushResult = try await adbExecutor.run(
                adbPath: configuration.adbPath,
                arguments: ["-s", serial, "push", configuration.scrcpyServerPath, sessionRemotePath]
            )
            if pushResult.status == 0 {
                self.activeRemoteServerPath = sessionRemotePath
            }
            try ensureStillActive(runID: runID)
            guard pushResult.status == 0 else {
                throw ScrcpyDriverError.adbCommandFailed(step: "push scrcpy-server", detail: pushResult.stderr)
            }

            // 2. 在本机回环地址 127.0.0.1 分配临时端口并创建本会话专属 reverse 规则。
            let loopbackListener = try LoopbackScrcpyListener()
            self.listener = loopbackListener

            let socketName = "scrcpy_\(scidHex)"
            let reverseSpec = "localabstract:\(socketName)"
            let tcpSpec = "tcp:\(loopbackListener.port)"

            let reverseResult = try await adbExecutor.run(
                adbPath: configuration.adbPath,
                arguments: ["-s", serial, "reverse", reverseSpec, tcpSpec]
            )
            if reverseResult.status == 0 {
                self.activeSocketName = socketName
            }
            try ensureStillActive(runID: runID)
            guard reverseResult.status == 0 else {
                throw ScrcpyDriverError.adbCommandFailed(step: "adb reverse", detail: reverseResult.stderr)
            }

            // 3. 经 ProcessSupervisor 启动手机端 scrcpy-server（首版关闭音频，仅投屏时关闭控制）。
            let codecArg = configuration.videoCodec == .hevc ? "h265" : "h264"
            let serverArgs = [
                "CLASSPATH=\(sessionRemotePath)",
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
                        await self?.handleUnexpectedInterruption(
                            reason: "scrcpy-server 异常退出（状态码 \(exitCode)）",
                            runID: runID
                        )
                    }
                }
            )
            self.processEntryID = spawned.entry.id
            self.didLaunchServerProcess = true
            try ensureStillActive(runID: runID)

            // 4. 按协议顺序接收视频连接与双向控制连接。
            let acceptTimeout = configuration.acceptTimeoutSeconds
            let vFD = try await acceptOnBackground(listener: loopbackListener, timeout: acceptTimeout)
            self.videoFD = vFD
            try ensureStillActive(runID: runID)

            var cFD: Int32 = -1
            if !isViewOnly {
                cFD = try await acceptOnBackground(listener: loopbackListener, timeout: acceptTimeout)
                self.controlFD = cFD
                try ensureStillActive(runID: runID)
                if !session.currentSnapshot.isViewOnly {
                    let conn = ScrcpyControlConnection(fileDescriptor: cFD)
                    _ = session.attachControlConnection(conn)
                }
                controlLoopStarted = true
                startControlDrainLoop(fd: cFD, runID: runID)
            }

            // 已接受必需连接后即可关闭监听套接字，不再接受其他本机连接。
            loopbackListener.close()
            self.listener = nil

            // 5. 同步等待读取首部（64B 设备名 + 4B codec + 12B 初始会话分辨率），再转入持续后台解码循环。
            videoLoopStarted = true
            let (header, headerReceivedAt) = try await startVideoStreamAndAwaitHeader(
                fd: vFD,
                runID: runID,
                timeoutSeconds: acceptTimeout
            )
            try ensureStillActive(runID: runID)
            isHeaderDelivered = true

            if let adbMonitor {
                await adbMonitor.registerAndroidSession(session)
                try ensureStillActive(runID: runID)
            }

            // 同步首帧元数据到 DeviceSession（frameID 从 1 开始，后续旋转或分辨率变化严格单调递增）。
            // 若首部刚到达后视频流已中断或已收到流中旋转事件，绝不覆写新几何或再次开放控制态。
            let activeKey = activeStreamSessionLock.withLock { $0.sessionKey }
            if !isStopped && !hasHandledUnexpectedInterruption && activeRunID == runID,
               geometrySyncLock.withLock({ $0.expectedStreamSize == header.initialSize }) {
                _ = await session.acceptFrameMetadata(
                    session: activeKey,
                    frameID: 1,
                    sourceSize: header.initialSize,
                    orientation: .portrait0,
                    receivedAtNanoseconds: headerReceivedAt
                )
            }
            if !isViewOnly && !session.currentSnapshot.isViewOnly && desiredViewOnly != true && !isStopped && !hasHandledUnexpectedInterruption && activeRunID == runID {
                if cFD >= 0 && session.currentPermitSnapshot.activeConnectionID == nil {
                    let conn = ScrcpyControlConnection(fileDescriptor: cFD)
                    _ = session.attachControlConnection(conn)
                }
                let permitSnap = session.currentPermitSnapshot
                if permitSnap.session == activeKey, permitSnap.activeConnectionID != nil {
                    _ = await session.enableControl(
                        capabilities: Self.androidControlCapabilities(),
                        expectedSession: activeKey,
                        expectedConnectionEpoch: permitSnap.connectionEpoch
                    )
                    let afterEnable = session.currentPermitSnapshot
                    if afterEnable.session == activeKey,
                       afterEnable.connectionEpoch == permitSnap.connectionEpoch,
                       afterEnable.controlState.isReady,
                       !afterEnable.isInputAuthorized,
                       afterEnable.screenLockState.allowsRegularInput {
                        _ = await session.grantInputAuthorization(
                            owner: afterEnable.activeOwner ?? .localUser,
                            expectedSession: afterEnable.session,
                            expectedConnectionEpoch: afterEnable.connectionEpoch,
                            expectedAuthorizationSequence: afterEnable.authorizationSequence
                        )
                    }
                }
                if isStopped || hasHandledUnexpectedInterruption || activeRunID != runID || session.currentSnapshot.isViewOnly || desiredViewOnly == true {
                    if session.currentPermitSnapshot.activeConnectionID != nil {
                        session.detachControlConnection(allowTrustedCancel: false, reason: "会话状态已变更")
                    }
                }
            }

            return ScrcpyStartReport(
                session: activeKey,
                socketName: socketName,
                remoteServerPath: sessionRemotePath,
                localPort: loopbackListener.port,
                serverDeviceName: header.deviceName,
                codec: header.codec,
                initialVideoSize: header.initialSize,
                controlConnected: cFD >= 0 && isControlConnected,
                isViewOnly: isViewOnly || session.currentSnapshot.isViewOnly
            )
        } catch {
            _ = await stop()
            throw error
        }
    }

    private func ensureStillActive(runID: UUID) throws {
        guard !isStopped, !Task.isCancelled, activeRunID == runID else {
            throw ScrcpyDriverError.protocolFailure("scrcpy 会话在启动期间被停止")
        }
    }

    /// 切换仅投屏（单飞行串行合并，彻底消除跨 Actor 乱序、代次倒退、视频流冻屏及过渡窗口吞断流）。
    /// 切回可控态时挂载全新的不可重绑定 `ScrcpyControlConnection`，并严格遵循“新连接必须先核对新画面，再受护栏启控与授权”不变量。
    public func setViewOnly(_ viewOnly: Bool) async {
        if viewOnly && session.currentPermitSnapshot.activeConnectionID != nil {
            session.detachControlConnection(allowTrustedCancel: false, reason: "仅投屏模式已关闭控制")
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
            let runIDBefore = activeRunID
            if target && session.currentPermitSnapshot.activeConnectionID != nil {
                session.detachControlConnection(allowTrustedCancel: false, reason: "仅投屏模式已关闭控制")
            }
            await session.setViewOnly(target)
            let updatedKey = await session.currentSessionKey()

            // 若本轮挂起窗口内发生了视频断流或服务端退出，在此补做会话失效，绝不吞掉断流保护。
            if let pendingReason = pendingInterruptionReason {
                pendingInterruptionReason = nil
                desiredViewOnly = nil
                if session.currentPermitSnapshot.activeConnectionID != nil {
                    session.detachControlConnection(allowTrustedCancel: false, reason: pendingReason)
                }
                decoder.markStreamInterrupted()
                if !isStopped, session.currentSnapshot.videoState.isReady {
                    _ = await session.invalidateSessionAndBeginReconnect(
                        reason: pendingReason,
                        recoverable: true,
                        keepVideoFrozen: true
                    )
                }
                return
            }

            guard let runID = activeRunID,
                  (runIDBefore == nil || runID == runIDBefore),
                  !isStopped,
                  !hasHandledUnexpectedInterruption else {
                if (target || session.currentSnapshot.isViewOnly) && session.currentPermitSnapshot.activeConnectionID != nil {
                    session.detachControlConnection(allowTrustedCancel: false, reason: "仅投屏模式已关闭控制")
                }
                continue
            }

            // 只要 DeviceSession 代次推进，无论本次目标为 true 还是 false，都必须同步推进 trackedKey 与解码器水位线，
            // 保留已建好的参数集与硬解会话，避免未重发 SPS/PPS 时冻屏，并重置本代次帧号与几何去重缓存。
            let generationAdvanced: Bool = activeStreamSessionLock.withLock { state in
                guard state.runID == runID else { return false }
                if updatedKey.generation > state.sessionKey.generation {
                    state.sessionKey = updatedKey
                    return true
                }
                return false
            }
            if generationAdvanced {
                decoder.adoptSessionKey(updatedKey)
                geometrySyncLock.withLock { state in
                    state.lastSyncedSize = nil
                    state.nextMetadataFrameID = 1
                }
            }

            if desiredViewOnly != nil {
                continue
            }

            if target || session.currentSnapshot.isViewOnly {
                if session.currentPermitSnapshot.activeConnectionID != nil {
                    session.detachControlConnection(allowTrustedCancel: false, reason: "仅投屏模式已关闭控制")
                }
            } else if controlFD >= 0 && isHeaderDelivered {
                if session.currentPermitSnapshot.activeConnectionID == nil {
                    let freshConn = ScrcpyControlConnection(fileDescriptor: controlFD)
                    if let newEpoch = session.attachControlConnection(freshConn) {
                        geometrySyncLock.withLock { state in
                            state.lastSyncedSize = nil
                        }
                        _ = await session.enableControl(
                            capabilities: Self.androidControlCapabilities(),
                            expectedSession: updatedKey,
                            expectedConnectionEpoch: newEpoch
                        )
                        let afterEnable = session.currentPermitSnapshot
                        if afterEnable.session == updatedKey,
                           afterEnable.connectionEpoch == newEpoch,
                           afterEnable.controlState.isReady,
                           !afterEnable.isInputAuthorized,
                           afterEnable.screenLockState.allowsRegularInput {
                            _ = await session.grantInputAuthorization(
                                owner: afterEnable.activeOwner ?? .localUser,
                                expectedSession: afterEnable.session,
                                expectedConnectionEpoch: afterEnable.connectionEpoch,
                                expectedAuthorizationSequence: afterEnable.authorizationSequence
                            )
                        }
                    }
                }
                if let pendingReason = pendingInterruptionReason {
                    pendingInterruptionReason = nil
                    desiredViewOnly = nil
                    if session.currentPermitSnapshot.activeConnectionID != nil {
                        session.detachControlConnection(allowTrustedCancel: false, reason: pendingReason)
                    }
                    decoder.markStreamInterrupted()
                    if !isStopped, session.currentSnapshot.videoState.isReady {
                        _ = await session.invalidateSessionAndBeginReconnect(
                            reason: pendingReason,
                            recoverable: true,
                            keepVideoFrozen: true
                        )
                    }
                    return
                }
                if isStopped || hasHandledUnexpectedInterruption || activeRunID != runID || session.currentSnapshot.isViewOnly || desiredViewOnly == true {
                    if session.currentPermitSnapshot.activeConnectionID != nil {
                        session.detachControlConnection(allowTrustedCancel: false, reason: "会话状态已变更")
                    }
                }
            }
        }
    }

    /// 优雅停止会话：先在权威状态机内原子摘除并永久关闭控制连接（与任何在途 `write` 全序串行），再关闭套接字、停止手机端进程并仅移除本会话创建的 `adb reverse`。
    @discardableResult
    public func stop() async -> ScrcpyStopReport {
        // 在任何 await 之前同步置位终态并关闭监听/控制连接/套接字，阻断挂起窗口内并发 start() 复活与 FD 复用竞态。
        isStopped = true
        hasInvalidatedDecoder = true
        isHeaderDelivered = false
        desiredViewOnly = nil
        pendingInterruptionReason = nil
        activeRunID = nil
        activeStreamSessionLock.withLock { state in
            state.runID = nil
        }
        session.detachControlConnection(allowTrustedCancel: false, reason: "已停止 Android scrcpy 会话")
        frameSlot.setOnFrameAvailable(nil)
        metadataSyncContinuation?.finish()
        metadataSyncContinuation = nil
        metadataSyncTask?.cancel()
        metadataSyncTask = nil

        if videoFD >= 0 {
            let fd = videoFD
            let started = videoLoopStarted
            videoFD = -1
            videoLoopStarted = false
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            if started {
                // 延迟到 videoIOQueue 退出 recv 循环后再 close，消除多机并发 FD 复用竞态。
                videoIOQueue.async { Darwin.close(fd) }
            } else {
                Darwin.close(fd)
            }
        }
        if controlFD >= 0 {
            let fd = controlFD
            let started = controlLoopStarted
            controlFD = -1
            controlLoopStarted = false
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            if started {
                controlDrainQueue.async { Darwin.close(fd) }
            } else {
                Darwin.close(fd)
            }
        }
        listener?.close()
        listener = nil

        if let adbMonitor {
            await adbMonitor.unregisterAndroidSession(deviceID: deviceID)
        }

        if let entryID = processEntryID {
            processEntryID = nil
            await supervisor.stop(entryID: entryID, forceKill: false)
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

        // 仅清理本会话专属远端临时 jar（或在未启动服务端时清理回滚文件），绝不使用通配符或干扰其他会话。
        var remoteServerCleaned = false
        if let remotePath = activeRemoteServerPath {
            activeRemoteServerPath = nil
            let shouldRemoveRemote = configuration.usePerSessionRemotePath || !didLaunchServerProcess
            didLaunchServerProcess = false
            if shouldRemoveRemote {
                if let res = try? await adbExecutor.run(
                    adbPath: configuration.adbPath,
                    arguments: ["-s", identity.unsafeRawValue, "shell", "rm", "-f", remotePath]
                ) {
                    remoteServerCleaned = (res.status == 0)
                }
            }
        } else {
            didLaunchServerProcess = false
        }

        let metrics = decoder.metrics
        decoder.invalidate()
        await session.disconnect(reason: "已断开 Android scrcpy 会话")

        return ScrcpyStopReport(
            reverseRemoved: reverseRemoved,
            remoteServerCleaned: remoteServerCleaned,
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
        runID: UUID,
        timeoutSeconds: Double
    ) async throws -> (ScrcpyStreamHeader, UInt64) {
        let decoderRef = self.decoder
        let sessionRef = self.session
        let slotRef = self.frameSlot
        let timelineRef = self.timeline
        let clockRef = self.clock
        let devID = self.deviceID
        let queue = self.videoIOQueue
        let streamSessionLock = self.activeStreamSessionLock
        let geometrySyncLock = self.geometrySyncLock

        // 单一 FIFO 通道串行向 DeviceSession 投递几何变化，消除流中旋转时 Task 乱序导致旧尺寸倒灌的竞态。
        metadataSyncContinuation?.finish()
        metadataSyncTask?.cancel()
        let (metadataStream, metadataContinuation) = AsyncStream.makeStream(of: GeometryMetadataUpdate.self)
        self.metadataSyncContinuation = metadataContinuation
        self.metadataSyncTask = Task {
            for await update in metadataStream {
                guard await sessionRef.currentSessionKey() == update.session else { continue }
                let accepted = await sessionRef.acceptFrameMetadata(
                    session: update.session,
                    frameID: update.frameID,
                    sourceSize: update.sourceSize,
                    orientation: update.orientation,
                    activeCrop: update.activeCrop,
                    receivedAtNanoseconds: update.receivedAtNanoseconds
                )
                guard accepted != nil else {
                    // 若该帧因早于重连/冻结时间戳下界被内核拒收，清除去重缓存确保后续真实新帧继续同步。
                    geometrySyncLock.withLock { state in
                        if state.lastSyncedSize == update.sourceSize {
                            state.lastSyncedSize = nil
                        }
                    }
                    continue
                }
                // 若此前处于“重连/退出仅投屏后等待当前会话新画面”（.awaitingBinding），新画面核对通过后
                // 使用带 expectedStateRevision + requireAwaitingBinding 的规范受护栏入口恢复控制，绝不覆盖显式禁控。
                let snap = sessionRef.currentPermitSnapshot
                if !snap.isViewOnly,
                   snap.session == update.session,
                   snap.activeConnectionID != nil,
                   snap.videoState.isReady,
                   !snap.requiresFreshFrameForControl,
                   !snap.videoInputFrozen,
                   case .awaitingBinding = snap.controlState {
                    let enabled = await sessionRef.enableControl(
                        capabilities: nil,
                        expectedSession: snap.session,
                        expectedConnectionEpoch: snap.connectionEpoch,
                        expectedStateRevision: snap.stateRevision,
                        requireAwaitingBinding: true
                    )
                    if enabled {
                        let afterEnable = sessionRef.currentPermitSnapshot
                        if afterEnable.session == snap.session,
                           afterEnable.connectionEpoch == snap.connectionEpoch,
                           afterEnable.controlState.isReady,
                           !afterEnable.isInputAuthorized,
                           afterEnable.screenLockState.allowsRegularInput {
                            _ = await sessionRef.grantInputAuthorization(
                                owner: afterEnable.activeOwner ?? .localUser,
                                expectedSession: afterEnable.session,
                                expectedConnectionEpoch: afterEnable.connectionEpoch,
                                expectedAuthorizationSequence: afterEnable.authorizationSequence
                            )
                        }
                    }
                }
            }
        }

        // VideoToolbox 解出真实目标尺寸的新帧时才向 DeviceSession 开放新几何与输入：
        // - 拒绝与最新 .sessionSizeChanged 尺寸不符的旋转前在途旧帧；
        // - 旋转过渡期间输入已在 DevicePermitStateMachine 单锁内同步冻结，直到新方向帧真正解码进入 LatestFrameSlot 才恢复。
        slotRef.setOnFrameAvailable { snapshot in
            let streamState = streamSessionLock.withLock { $0 }
            guard streamState.runID == runID, streamState.sessionKey == snapshot.session else { return }
            let permitSnap = sessionRef.currentPermitSnapshot
            let awaitingFreshFrame = permitSnap.requiresFreshFrameForControl || permitSnap.videoInputFrozen
            let assignedFrameID: UInt64? = geometrySyncLock.withLock { state in
                if let expected = state.expectedStreamSize, snapshot.sourceSize != expected {
                    return nil
                }
                if !awaitingFreshFrame && state.lastSyncedSize == snapshot.sourceSize {
                    return nil
                }
                state.lastSyncedSize = snapshot.sourceSize
                let assigned = state.nextMetadataFrameID
                state.nextMetadataFrameID = assigned &+ 1
                return assigned
            }
            if let assignedFrameID {
                metadataContinuation.yield(
                    GeometryMetadataUpdate(
                        session: snapshot.session,
                        frameID: assignedFrameID,
                        sourceSize: snapshot.sourceSize,
                        orientation: snapshot.orientation,
                        activeCrop: snapshot.activeCrop,
                        receivedAtNanoseconds: snapshot.receivedAtNanoseconds
                    )
                )
            }
        }

        return try await withCheckedThrowingContinuation { continuation in
            let headerContLock = OSAllocatedUnfairLock<CheckedContinuation<(ScrcpyStreamHeader, UInt64), Error>?>(initialState: continuation)

            // 超时保护：若服务端未在限时内发送视频流头，立即返回错误。
            Task {
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                if let pending = headerContLock.withLock({ c -> CheckedContinuation<(ScrcpyStreamHeader, UInt64), Error>? in
                    let prev = c; c = nil; return prev
                }) {
                    pending.resume(throwing: ScrcpyDriverError.socketAcceptTimedOut(channel: "video-header"))
                }
            }

            queue.async { [weak self] in
                defer {
                    metadataContinuation.finish()
                }
                var demuxer = ScrcpyStreamDemuxer()
                var readBuf = [UInt8](repeating: 0, count: 65536)
                var headerDelivered = false
                var streamTerminationReason: String?

                while true {
                    let preState = streamSessionLock.withLock { $0 }
                    guard preState.runID == runID else { break }

                    let n = readBuf.withUnsafeMutableBytes { buf in
                        Darwin.recv(fd, buf.baseAddress, buf.count, 0)
                    }
                    let currentStreamState = streamSessionLock.withLock { $0 }
                    guard currentStreamState.runID == runID else { break }
                    let trackedSession = currentStreamState.sessionKey

                    if n > 0 {
                        let chunk = Data(readBuf[0..<n])
                        do {
                            let events = try demuxer.feed(chunk)
                            for event in events {
                                switch event {
                                case .header(let header):
                                    headerDelivered = true
                                    let headerAt = clockRef.nowNanoseconds()
                                    geometrySyncLock.withLock { state in
                                        state.expectedStreamSize = header.initialSize
                                        state.lastSyncedSize = header.initialSize
                                        state.nextMetadataFrameID = 2
                                    }
                                    if let pending = headerContLock.withLock({ c -> CheckedContinuation<(ScrcpyStreamHeader, UInt64), Error>? in
                                        let prev = c; c = nil; return prev
                                    }) {
                                        pending.resume(returning: (header, headerAt))
                                    }
                                case .sessionSizeChanged(let newSize, _):
                                    let latestState = streamSessionLock.withLock { $0 }
                                    guard latestState.runID == runID else { continue }
                                    let expectedKey = latestState.sessionKey
                                    // 流中旋转/尺寸变化：
                                    // 1) 在 DevicePermitStateMachine 单锁内同步冻结输入并推进冻结代次与时间戳下界，按可信策略结束在途旧方向手势；
                                    // 2) 通知解码器等待新方向关键帧；
                                    // 3) 仅投屏模式同步更新元数据尺寸供界面布局；有控模式等待新方向帧真正解码进入 LatestFrameSlot 后由 onFrameAvailable 开放新坐标系。
                                    let isViewOnlyNow = sessionRef.currentSnapshot.isViewOnly
                                    sessionRef.freezeVideoInputForGeometryTransition(allowTrustedCancel: true)
                                    decoderRef.markStreamInterrupted()
                                    if isViewOnlyNow {
                                        let assignedFrameID = geometrySyncLock.withLock { state -> UInt64 in
                                            state.expectedStreamSize = newSize
                                            state.lastSyncedSize = newSize
                                            let assigned = state.nextMetadataFrameID
                                            state.nextMetadataFrameID = assigned &+ 1
                                            return assigned
                                        }
                                        metadataContinuation.yield(
                                            GeometryMetadataUpdate(
                                                session: expectedKey,
                                                frameID: assignedFrameID,
                                                sourceSize: newSize,
                                                orientation: .portrait0,
                                                activeCrop: .full,
                                                receivedAtNanoseconds: clockRef.nowNanoseconds()
                                            )
                                        )
                                    } else {
                                        geometrySyncLock.withLock { state in
                                            state.expectedStreamSize = newSize
                                            state.lastSyncedSize = nil
                                        }
                                    }
                                case .unit(let unit):
                                    let latestState = streamSessionLock.withLock { $0 }
                                    guard latestState.runID == runID else { continue }
                                    let activeKey = sessionRef.currentSnapshot.session
                                    if activeKey == latestState.sessionKey {
                                        decoderRef.enqueue(unit, for: activeKey)
                                    }
                                }
                            }
                        } catch {
                            streamTerminationReason = "scrcpy 视频流解析异常：\(error)"
                            if let pending = headerContLock.withLock({ c -> CheckedContinuation<(ScrcpyStreamHeader, UInt64), Error>? in
                                let prev = c; c = nil; return prev
                            }) {
                                pending.resume(throwing: error)
                            }
                            timelineRef.record(
                                deviceID: devID,
                                sessionGeneration: trackedSession.generation,
                                category: "ScrcpySessionDriver",
                                level: .error,
                                message: "scrcpy 视频流解析异常：\(error)"
                            )
                            break
                        }
                    } else if n == 0 {
                        if headerDelivered {
                            do {
                                try demuxer.finishAndValidateEOF()
                                streamTerminationReason = "scrcpy 视频流意外断开（EOF）"
                            } catch {
                                streamTerminationReason = "scrcpy 视频流中段截断（\(error)）"
                                timelineRef.record(
                                    deviceID: devID,
                                    sessionGeneration: trackedSession.generation,
                                    category: "ScrcpySessionDriver",
                                    level: .error,
                                    message: "scrcpy 视频流中段截断：\(error)"
                                )
                            }
                        }
                        break
                    } else if errno == EINTR {
                        continue
                    } else {
                        let recvErr = errno
                        if headerDelivered {
                            streamTerminationReason = "scrcpy 视频流读取中断（errno=\(recvErr)）"
                        }
                        break
                    }
                }

                if let pending = headerContLock.withLock({ c -> CheckedContinuation<(ScrcpyStreamHeader, UInt64), Error>? in
                    let prev = c; c = nil; return prev
                }) {
                    pending.resume(throwing: ScrcpyDriverError.protocolFailure("视频流在收到首部前断开"))
                } else if headerDelivered, let reason = streamTerminationReason {
                    let driverRef = self
                    Task {
                        await driverRef?.handleUnexpectedInterruption(reason: reason, runID: runID)
                    }
                }
            }
        }
    }

    /// 持续排空控制回包（设备剪贴板与确认包），不阻塞服务端发送缓冲，也不记录剪贴板原文。
    private func startControlDrainLoop(fd: Int32, runID: UUID) {
        let streamSessionLock = self.activeStreamSessionLock
        controlDrainQueue.async {
            var discard = [UInt8](repeating: 0, count: 4096)
            while streamSessionLock.withLock({ $0.runID == runID }) {
                let n = discard.withUnsafeMutableBytes { buf in
                    Darwin.recv(fd, buf.baseAddress, buf.count, 0)
                }
                if n > 0 { continue }
                if n < 0 && errno == EINTR { continue }
                break
            }
        }
    }

    /// 统一处理视频断流/解析异常与服务端意外退出。
    /// 在任何 await 之前同步置位 `hasHandledUnexpectedInterruption` 并在权威状态机内摘除控制连接，
    /// 彻底消除 Actor 重入竞态导致的双次递增代次或覆盖 `stop()`。
    private func handleUnexpectedInterruption(reason: String, runID: UUID) async {
        guard !isStopped, activeRunID == runID, !hasHandledUnexpectedInterruption else { return }
        hasHandledUnexpectedInterruption = true
        isHeaderDelivered = false
        session.detachControlConnection(allowTrustedCancel: false, reason: reason)
        decoder.markStreamInterrupted()

        let trackedKey = activeStreamSessionLock.withLock { $0.sessionKey }
        if session.currentSnapshot.session == trackedKey {
            _ = await session.invalidateSessionAndBeginReconnect(
                reason: reason,
                recoverable: true,
                keepVideoFrozen: true
            )
        } else if isApplyingViewOnly {
            // 单飞行 setViewOnly 循环正在推进代次但尚未回写 trackedKey，由其本轮恢复后立即补做会话失效。
            pendingInterruptionReason = reason
        }
    }
}
