import Darwin
import Foundation
import os

/// 外部子进程角色。
public enum ManagedProcessRole: String, Sendable, Codable, Hashable {
    case androidScrcpy
    case adbTracker
    case airPlayReceiver
    case iPhoneBridge
    case customHelper
}

/// 持久化账本中的单条子进程记录（ADR 0005）。
public struct ProcessLedgerEntry: Sendable, Codable, Equatable, Identifiable {
    public let id: UUID
    public let role: ManagedProcessRole
    public let deviceID: UUID
    public let sessionGeneration: UInt64
    public let pid: Int32
    public let processGroupID: Int32
    /// 进程启动时刻（Unix 微秒），崩溃恢复时同时校验 PID 与启动时间，防止误杀被操作系统复用的 PID。
    public let startTimeUnixMicros: Int64
    public let localPorts: [UInt16]
    public let adbForwardSpecs: [String]
    public let tempFilePaths: [String]

    public init(
        id: UUID = UUID(),
        role: ManagedProcessRole,
        deviceID: UUID,
        sessionGeneration: UInt64,
        pid: Int32,
        processGroupID: Int32,
        startTimeUnixMicros: Int64,
        localPorts: [UInt16] = [],
        adbForwardSpecs: [String] = [],
        tempFilePaths: [String] = []
    ) {
        self.id = id
        self.role = role
        self.deviceID = deviceID
        self.sessionGeneration = sessionGeneration
        self.pid = pid
        self.processGroupID = processGroupID
        self.startTimeUnixMicros = startTimeUnixMicros
        self.localPorts = localPorts
        self.adbForwardSpecs = adbForwardSpecs
        self.tempFilePaths = tempFilePaths
    }
}

/// 启动子进程的规格。
public struct ProcessLaunchSpec: Sendable, Equatable {
    public let role: ManagedProcessRole
    public let deviceID: UUID
    public let sessionGeneration: UInt64
    public let executablePath: String
    public let arguments: [String]
    public let environment: [String: String]
    public let localPorts: [UInt16]
    public let adbForwardSpecs: [String]
    public let tempFilePaths: [String]

    public init(
        role: ManagedProcessRole,
        deviceID: UUID,
        sessionGeneration: UInt64,
        executablePath: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        localPorts: [UInt16] = [],
        adbForwardSpecs: [String] = [],
        tempFilePaths: [String] = []
    ) {
        self.role = role
        self.deviceID = deviceID
        self.sessionGeneration = sessionGeneration
        self.executablePath = executablePath
        self.arguments = arguments
        self.environment = environment
        self.localPorts = localPorts
        self.adbForwardSpecs = adbForwardSpecs
        self.tempFilePaths = tempFilePaths
    }
}

/// 进程运行句柄抽象，支持真实进程与离线假子进程。
public protocol ManagedProcessHandle: AnyObject, Sendable {
    var pid: Int32 { get }
    var processGroupID: Int32 { get }
    var startTimeUnixMicros: Int64 { get }
    var isRunning: Bool { get }
    /// 向子进程标准输入同步写入字节（供版本化 NDJSON 管道协议与同步输入临界区使用）。
    func writeStdin(_ data: Data) throws
    /// 关闭标准输入以通知子进程父端已结束（ADR 0005 stdin EOF 退出机制）。
    func closeStdin()
    func terminateGracefully()
    func killProcessGroup()
}

public extension ManagedProcessHandle {
    func writeStdin(_ data: Data) throws {
        throw ProcessSupervisorError.stdinUnavailable
    }

    func closeStdin() {}
}

/// 进程执行与系统查询抽象，允许在不启动真实外部进程的情况下完整测试崩溃恢复、PID 复用与限流。
public protocol ProcessExecutionBackend: Sendable {
    func launch(
        spec: ProcessLaunchSpec,
        onStdoutLine: @escaping @Sendable (Data) -> Void,
        onStderrLine: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void
    ) throws -> any ManagedProcessHandle

    /// 查询系统中某个 PID 当前对应的真实启动时间（Unix 微秒）；进程不存在或已退出返回 nil。
    func processStartTimeUnixMicros(pid: Int32) -> Int64?

    /// 结束指定的进程或进程组。
    func terminateOrphan(pid: Int32, processGroupID: Int32) -> Bool

    /// 删除账本记录的临时文件。
    func removeTempFile(atPath path: String)
}

/// 崩溃恢复摘要。
public struct OrphanRecoveryReport: Sendable, Equatable {
    public let terminatedPIDs: [Int32]
    public let skippedReusedPIDs: [Int32]
    public let alreadyExitedPIDs: [Int32]
    public let removedTempFiles: [String]
    public let ledgerWasCorrupted: Bool

    public init(
        terminatedPIDs: [Int32],
        skippedReusedPIDs: [Int32],
        alreadyExitedPIDs: [Int32],
        removedTempFiles: [String],
        ledgerWasCorrupted: Bool
    ) {
        self.terminatedPIDs = terminatedPIDs
        self.skippedReusedPIDs = skippedReusedPIDs
        self.alreadyExitedPIDs = alreadyExitedPIDs
        self.removedTempFiles = removedTempFiles
        self.ledgerWasCorrupted = ledgerWasCorrupted
    }
}

/// 重启限流判定结果。
public enum RestartDecision: Sendable, Equatable {
    case allowAutoRestart(attemptInWindow: Int, maxAttempts: Int)
    case manualRecoveryRequired(reason: String)
}

public enum ProcessSupervisorError: Error, Sendable, Equatable {
    case launchFailed(String)
    case restartRateLimitExceeded(deviceID: UUID)
    case stdinUnavailable
    case stdinWriteFailed(String)
}

/// 原子持久化的进程账本存储（写入临时文件并原子替换）。
public struct ProcessLedgerStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func load() -> (entries: [ProcessLedgerEntry], corrupted: Bool) {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return ([], false)
        }
        do {
            let data = try Data(contentsOf: fileURL)
            if data.isEmpty { return ([], false) }
            let entries = try JSONDecoder().decode([ProcessLedgerEntry].self, from: data)
            return (entries, false)
        } catch {
            return ([], true)
        }
    }

    public func saveAtomic(_ entries: [ProcessLedgerEntry]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(entries)
        try data.write(to: fileURL, options: [.atomic])
    }
}

/// macOS 真实子进程执行后端（独立进程组 + stdin/stdout/stderr 管道 + Darwin sysctl 启动时间核验）。
public final class DarwinProcessBackend: ProcessExecutionBackend {
    private final class Handle: ManagedProcessHandle, @unchecked Sendable {
        let process: Process
        let pid: Int32
        let processGroupID: Int32
        let startTimeUnixMicros: Int64
        private let stdinLock: OSAllocatedUnfairLock<FileHandle?>

        init(process: Process, stdinWriter: FileHandle, startTimeUnixMicros: Int64) {
            self.process = process
            self.pid = process.processIdentifier
            self.processGroupID = process.processIdentifier
            self.startTimeUnixMicros = startTimeUnixMicros
            self.stdinLock = OSAllocatedUnfairLock(initialState: stdinWriter)
        }

        var isRunning: Bool { process.isRunning }

        func writeStdin(_ data: Data) throws {
            let result: Result<Void, ProcessSupervisorError> = stdinLock.withLock { handle in
                guard let handle else { return .failure(.stdinUnavailable) }
                do {
                    try handle.write(contentsOf: data)
                    return .success(())
                } catch {
                    return .failure(.stdinWriteFailed(error.localizedDescription))
                }
            }
            try result.get()
        }

        func closeStdin() {
            let handle = stdinLock.withLock { current -> FileHandle? in
                let prev = current
                current = nil
                return prev
            }
            try? handle?.close()
        }

        func terminateGracefully() {
            closeStdin()
            if process.isRunning {
                process.terminate()
            }
        }

        func killProcessGroup() {
            closeStdin()
            if processGroupID > 0 {
                _ = Darwin.kill(-processGroupID, SIGKILL)
            }
            if pid > 0 {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
    }

    public init() {}

    public func launch(
        spec: ProcessLaunchSpec,
        onStdoutLine: @escaping @Sendable (Data) -> Void,
        onStderrLine: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void
    ) throws -> any ManagedProcessHandle {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: spec.executablePath)
        process.arguments = spec.arguments
        if !spec.environment.isEmpty {
            var env = ProcessInfo.processInfo.environment
            for (k, v) in spec.environment { env[k] = v }
            process.environment = env
        }

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdoutBuffer = OSAllocatedUnfairLock<Data>(initialState: Data())
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let lines: [Data] = stdoutBuffer.withLock { buf in
                buf.append(chunk)
                var extracted: [Data] = []
                while let nlIndex = buf.firstIndex(of: 0x0A) {
                    let line = Data(buf[buf.startIndex..<nlIndex])
                    buf.removeSubrange(buf.startIndex...nlIndex)
                    if !line.isEmpty {
                        extracted.append(line)
                    }
                }
                return extracted
            }
            for line in lines {
                onStdoutLine(line)
            }
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            guard let chunk = String(data: data, encoding: .utf8) else { return }
            for line in chunk.split(whereSeparator: \.isNewline) {
                onStderrLine(String(line))
            }
        }

        process.terminationHandler = { proc in
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            // 读取退出前残余的 stdout 完整行。
            let remaining = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            if !remaining.isEmpty {
                let tailLines: [Data] = stdoutBuffer.withLock { buf in
                    buf.append(remaining)
                    var extracted: [Data] = []
                    while let nlIndex = buf.firstIndex(of: 0x0A) {
                        let line = Data(buf[buf.startIndex..<nlIndex])
                        buf.removeSubrange(buf.startIndex...nlIndex)
                        if !line.isEmpty { extracted.append(line) }
                    }
                    if !buf.isEmpty {
                        extracted.append(buf)
                        buf.removeAll()
                    }
                    return extracted
                }
                for line in tailLines {
                    onStdoutLine(line)
                }
            }
            onExit(proc.terminationStatus)
        }

        do {
            try process.run()
        } catch {
            throw ProcessSupervisorError.launchFailed(error.localizedDescription)
        }

        let pid = process.processIdentifier
        _ = setpgid(pid, pid)
        let startTime = processStartTimeUnixMicros(pid: pid) ?? Int64(Date().timeIntervalSince1970 * 1_000_000)
        return Handle(process: process, stdinWriter: stdinPipe.fileHandleForWriting, startTimeUnixMicros: startTime)
    }

    public func processStartTimeUnixMicros(pid: Int32) -> Int64? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let status = sysctl(&mib, u_int(mib.count), &info, &size, nil, 0)
        guard status == 0, size > 0 else { return nil }
        let tv = info.kp_proc.p_starttime
        return Int64(tv.tv_sec) * 1_000_000 + Int64(tv.tv_usec)
    }

    public func terminateOrphan(pid: Int32, processGroupID: Int32) -> Bool {
        guard pid > 0 else { return false }
        let groupResult = processGroupID > 0 ? Darwin.kill(-processGroupID, SIGTERM) : -1
        let pidResult = Darwin.kill(pid, SIGTERM)
        return groupResult == 0 || pidResult == 0
    }

    public func removeTempFile(atPath path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }
}

/// 统一的外部进程监管器（ADR 0005）。
/// 所有平台适配器必须通过 ProcessSupervisor 启动、停止和回收子进程。
public actor ProcessSupervisor {
    private struct ActiveProcess {
        let entry: ProcessLedgerEntry
        let handle: any ManagedProcessHandle
    }

    private let backend: any ProcessExecutionBackend
    private let ledgerStore: ProcessLedgerStore
    private let timeline: EventTimeline
    private let clock: any MonotonicClock
    private let maxRestartsPerMinute: Int
    private let restartWindowNanoseconds: UInt64 = 60_000_000_000

    private var activeProcesses: [UUID: ActiveProcess] = [:]
    private var restartHistoryByDevice: [UUID: [UInt64]] = [:]

    public init(
        ledgerURL: URL,
        backend: any ProcessExecutionBackend = DarwinProcessBackend(),
        timeline: EventTimeline = EventTimeline(),
        clock: any MonotonicClock = SystemMonotonicClock(),
        maxRestartsPerMinute: Int = 3
    ) {
        self.ledgerStore = ProcessLedgerStore(fileURL: ledgerURL)
        self.backend = backend
        self.timeline = timeline
        self.clock = clock
        self.maxRestartsPerMinute = max(1, maxRestartsPerMinute)
    }

    /// 启动时回收上次崩溃遗留的孤儿进程。
    /// 仅当 PID 存活且启动时间与账本记录一致时才终止，避免误杀被复用的 PID。
    public func recoverOrphans() -> OrphanRecoveryReport {
        let (entries, corrupted) = ledgerStore.load()
        if corrupted {
            timeline.record(
                category: "ProcessSupervisor",
                level: .warning,
                message: "检测到进程账本损坏，已重置账本且未误杀外部进程"
            )
            try? ledgerStore.saveAtomic([])
            return OrphanRecoveryReport(
                terminatedPIDs: [],
                skippedReusedPIDs: [],
                alreadyExitedPIDs: [],
                removedTempFiles: [],
                ledgerWasCorrupted: true
            )
        }

        var terminated: [Int32] = []
        var skippedReused: [Int32] = []
        var alreadyExited: [Int32] = []
        var removedTemps: [String] = []

        for entry in entries {
            if let liveStart = backend.processStartTimeUnixMicros(pid: entry.pid) {
                if liveStart == entry.startTimeUnixMicros {
                    if backend.terminateOrphan(pid: entry.pid, processGroupID: entry.processGroupID) {
                        terminated.append(entry.pid)
                    }
                } else {
                    skippedReused.append(entry.pid)
                    timeline.record(
                        deviceID: entry.deviceID,
                        sessionGeneration: entry.sessionGeneration,
                        category: "ProcessSupervisor",
                        level: .info,
                        message: "跳过已复用 PID=\(entry.pid) 的非 Flyn 进程"
                    )
                }
            } else {
                alreadyExited.append(entry.pid)
            }

            for path in entry.tempFilePaths {
                backend.removeTempFile(atPath: path)
                removedTemps.append(path)
            }
        }

        try? ledgerStore.saveAtomic([])
        return OrphanRecoveryReport(
            terminatedPIDs: terminated,
            skippedReusedPIDs: skippedReused,
            alreadyExitedPIDs: alreadyExited,
            removedTempFiles: removedTemps,
            ledgerWasCorrupted: false
        )
    }

    /// 启动受监管子进程，写入持久化账本，stderr 自动脱敏写入时间线。
    /// 返回账本条目与受监管句柄，便于桥接驱动进行同步 stdin 管道写入。
    public func spawnWithHandle(
        _ spec: ProcessLaunchSpec,
        isAutomaticRestart: Bool = false,
        onStdoutLine: @escaping @Sendable (Data) -> Void = { _ in },
        onUnexpectedExit: (@Sendable (UUID, Int32) -> Void)? = nil
    ) throws -> (entry: ProcessLedgerEntry, handle: any ManagedProcessHandle) {
        if isAutomaticRestart {
            let decision = evaluateRestartLimit(for: spec.deviceID)
            if case .manualRecoveryRequired = decision {
                throw ProcessSupervisorError.restartRateLimitExceeded(deviceID: spec.deviceID)
            }
        }

        let entryID = UUID()
        let deviceID = spec.deviceID
        let generation = spec.sessionGeneration
        let role = spec.role
        let timelineRef = self.timeline

        let handle = try backend.launch(
            spec: spec,
            onStdoutLine: onStdoutLine,
            onStderrLine: { line in
                timelineRef.record(
                    deviceID: deviceID,
                    sessionGeneration: generation,
                    category: "subprocess.\(role.rawValue)",
                    level: .warning,
                    message: line
                )
            },
            onExit: { [weak self] exitCode in
                Task {
                    await self?.handleProcessExited(entryID: entryID, exitCode: exitCode, onUnexpectedExit: onUnexpectedExit)
                }
            }
        )

        let entry = ProcessLedgerEntry(
            id: entryID,
            role: spec.role,
            deviceID: spec.deviceID,
            sessionGeneration: spec.sessionGeneration,
            pid: handle.pid,
            processGroupID: handle.processGroupID,
            startTimeUnixMicros: handle.startTimeUnixMicros,
            localPorts: spec.localPorts,
            adbForwardSpecs: spec.adbForwardSpecs,
            tempFilePaths: spec.tempFilePaths
        )

        activeProcesses[entryID] = ActiveProcess(entry: entry, handle: handle)
        persistLedger()
        return (entry, handle)
    }

    public func spawn(
        _ spec: ProcessLaunchSpec,
        isAutomaticRestart: Bool = false,
        onUnexpectedExit: (@Sendable (UUID, Int32) -> Void)? = nil
    ) throws -> ProcessLedgerEntry {
        try spawnWithHandle(spec, isAutomaticRestart: isAutomaticRestart, onUnexpectedExit: onUnexpectedExit).entry
    }

    /// 判断某台设备是否允许自动重启（每台设备 1 分钟内最多自动重启 3 次，超过转手动恢复）。
    public func evaluateRestartLimit(for deviceID: UUID) -> RestartDecision {
        let now = clock.nowNanoseconds()
        let cutoff = now > restartWindowNanoseconds ? (now - restartWindowNanoseconds) : 0
        var history = (restartHistoryByDevice[deviceID] ?? []).filter { $0 >= cutoff }

        if history.count >= maxRestartsPerMinute {
            restartHistoryByDevice[deviceID] = history
            return .manualRecoveryRequired(
                reason: "1 分钟内自动重启已达 \(maxRestartsPerMinute) 次上限，请检查设备后手动恢复"
            )
        }

        history.append(now)
        restartHistoryByDevice[deviceID] = history
        return .allowAutoRestart(attemptInWindow: history.count, maxAttempts: maxRestartsPerMinute)
    }

    /// 停止单个受监管进程并清理其账本条目与临时文件。
    public func stop(entryID: UUID, forceKill: Bool = false, gracefulTimeoutNanoseconds: UInt64 = 1_500_000_000) async {
        guard let active = activeProcesses.removeValue(forKey: entryID) else { return }
        if forceKill {
            active.handle.killProcessGroup()
        } else {
            active.handle.terminateGracefully()
            if active.handle.isRunning {
                let deadline = DispatchTime.now().uptimeNanoseconds &+ gracefulTimeoutNanoseconds
                while active.handle.isRunning && DispatchTime.now().uptimeNanoseconds < deadline {
                    try? await Task.sleep(for: .milliseconds(25))
                }
                if active.handle.isRunning {
                    active.handle.killProcessGroup()
                }
            }
        }
        for tempPath in active.entry.tempFilePaths {
            backend.removeTempFile(atPath: tempPath)
        }
        persistLedger()
    }

    /// 仅回收属于指定设备会话的进程，绝不影响其他设备。
    public func stopAll(forDevice deviceID: UUID, forceKill: Bool = false) async {
        let ids = activeProcesses.values
            .filter { $0.entry.deviceID == deviceID }
            .map { $0.entry.id }
        for id in ids {
            await stop(entryID: id, forceKill: forceKill)
        }
    }

    /// 退出前清理 Flyn 自己创建的全部受监管进程。
    public func stopAll(forceKill: Bool = false) async {
        let ids = Array(activeProcesses.keys)
        for id in ids {
            await stop(entryID: id, forceKill: forceKill)
        }
    }

    public func runningEntries() -> [ProcessLedgerEntry] {
        activeProcesses.values.map(\.entry)
    }

    private func handleProcessExited(
        entryID: UUID,
        exitCode: Int32,
        onUnexpectedExit: (@Sendable (UUID, Int32) -> Void)?
    ) {
        guard let active = activeProcesses.removeValue(forKey: entryID) else { return }
        for tempPath in active.entry.tempFilePaths {
            backend.removeTempFile(atPath: tempPath)
        }
        persistLedger()

        if exitCode != 0 {
            timeline.record(
                deviceID: active.entry.deviceID,
                sessionGeneration: active.entry.sessionGeneration,
                category: "ProcessSupervisor",
                level: .error,
                message: "子进程 \(active.entry.role.rawValue) 异常退出，状态码 \(exitCode)"
            )
            onUnexpectedExit?(active.entry.deviceID, exitCode)
        }
    }

    private func persistLedger() {
        let entries = activeProcesses.values.map(\.entry)
        try? ledgerStore.saveAtomic(entries)
    }
}
