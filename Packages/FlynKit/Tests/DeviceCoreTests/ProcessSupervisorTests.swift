import DeviceCore
import Foundation
import Testing
import os

private final class FakeProcessHandle: ManagedProcessHandle, @unchecked Sendable {
    let pid: Int32
    let processGroupID: Int32
    let startTimeUnixMicros: Int64
    private let stateLock: OSAllocatedUnfairLock<(running: Bool, gracefulCount: Int, killCount: Int)>
    private let onExitCallback: @Sendable (Int32) -> Void
    private let onStderrCallback: @Sendable (String) -> Void

    init(
        pid: Int32,
        startTimeUnixMicros: Int64,
        onStderr: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void
    ) {
        self.pid = pid
        self.processGroupID = pid
        self.startTimeUnixMicros = startTimeUnixMicros
        self.stateLock = OSAllocatedUnfairLock(initialState: (true, 0, 0))
        self.onStderrCallback = onStderr
        self.onExitCallback = onExit
    }

    var isRunning: Bool { stateLock.withLock { $0.running } }
    var killCount: Int { stateLock.withLock { $0.killCount } }

    func terminateGracefully() {
        stateLock.withLock {
            $0.gracefulCount += 1
            $0.running = false
        }
    }

    func killProcessGroup() {
        stateLock.withLock {
            $0.killCount += 1
            $0.running = false
        }
    }

    func emitStderr(_ line: String) {
        onStderrCallback(line)
    }

    func simulateCrash(exitCode: Int32) {
        stateLock.withLock { $0.running = false }
        onExitCallback(exitCode)
    }
}

private final class FakeProcessBackend: ProcessExecutionBackend, @unchecked Sendable {
    private struct State {
        var nextPID: Int32 = 4000
        var liveStartTimes: [Int32: Int64] = [:]
        var terminatedOrphans: [Int32] = []
        var removedTempFiles: [String] = []
        var launchedHandles: [Int32: FakeProcessHandle] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func seedLiveProcess(pid: Int32, startTimeUnixMicros: Int64) {
        lock.withLock { $0.liveStartTimes[pid] = startTimeUnixMicros }
    }

    func handle(for pid: Int32) -> FakeProcessHandle? {
        lock.withLock { $0.launchedHandles[pid] }
    }

    var terminatedOrphans: [Int32] { lock.withLock { $0.terminatedOrphans } }
    var removedTempFiles: [String] { lock.withLock { $0.removedTempFiles } }

    func launch(
        spec: ProcessLaunchSpec,
        onStdoutLine: @escaping @Sendable (Data) -> Void,
        onStderrLine: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void
    ) throws -> any ManagedProcessHandle {
        lock.withLock { state in
            let pid = state.nextPID
            state.nextPID += 1
            let startTime: Int64 = 1_700_000_000_000_000 + Int64(pid)
            let handle = FakeProcessHandle(
                pid: pid,
                startTimeUnixMicros: startTime,
                onStderr: onStderrLine,
                onExit: onExit
            )
            state.liveStartTimes[pid] = startTime
            state.launchedHandles[pid] = handle
            return handle
        }
    }

    func processStartTimeUnixMicros(pid: Int32) -> Int64? {
        lock.withLock { $0.liveStartTimes[pid] }
    }

    func terminateOrphan(pid: Int32, processGroupID: Int32) -> Bool {
        lock.withLock { state in
            guard state.liveStartTimes[pid] != nil else { return false }
            state.liveStartTimes.removeValue(forKey: pid)
            state.terminatedOrphans.append(pid)
            return true
        }
    }

    func removeTempFile(atPath path: String) {
        lock.withLock { $0.removedTempFiles.append(path) }
    }
}

@Suite("ProcessSupervisor 与日志脱敏测试（ADR 0005）")
struct ProcessSupervisorTests {
    private func makeTempLedgerURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-ledger-\(UUID().uuidString)")
            .appendingPathComponent("processes.json")
    }

    @Test("崩溃恢复只结束 PID 与启动时间均匹配的进程，跳过被复用的 PID")
    func crashRecoveryProtectsReusedPIDAndCleansMatchingOrphan() async throws {
        let ledgerURL = makeTempLedgerURL()
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let deviceID = UUID()
        let entries = [
            ProcessLedgerEntry(
                role: .iPhoneBridge,
                deviceID: deviceID,
                sessionGeneration: 1,
                pid: 9001,
                processGroupID: 9001,
                startTimeUnixMicros: 111_000,
                tempFilePaths: ["/tmp/flyn-orphan-1.sock"]
            ),
            ProcessLedgerEntry(
                role: .airPlayReceiver,
                deviceID: deviceID,
                sessionGeneration: 1,
                pid: 9002,
                processGroupID: 9002,
                startTimeUnixMicros: 222_000,
                tempFilePaths: ["/tmp/flyn-orphan-2.tmp"]
            ),
            ProcessLedgerEntry(
                role: .androidScrcpy,
                deviceID: deviceID,
                sessionGeneration: 1,
                pid: 9003,
                processGroupID: 9003,
                startTimeUnixMicros: 333_000
            )
        ]
        try ProcessLedgerStore(fileURL: ledgerURL).saveAtomic(entries)

        let backend = FakeProcessBackend()
        // 9001 启动时间一致（真孤儿）；9002 启动时间不同（被其他应用复用）；9003 已退出。
        backend.seedLiveProcess(pid: 9001, startTimeUnixMicros: 111_000)
        backend.seedLiveProcess(pid: 9002, startTimeUnixMicros: 999_999)

        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let report = await supervisor.recoverOrphans()

        #expect(report.ledgerWasCorrupted == false)
        #expect(report.terminatedPIDs == [9001])
        #expect(report.skippedReusedPIDs == [9002])
        #expect(report.alreadyExitedPIDs == [9003])
        #expect(backend.terminatedOrphans == [9001])
        #expect(Set(report.removedTempFiles) == Set(["/tmp/flyn-orphan-1.sock", "/tmp/flyn-orphan-2.tmp"]))
    }

    @Test("账本损坏时不崩溃、不误杀外部进程，并自动重置账本")
    func handlesCorruptLedgerGracefully() async throws {
        let ledgerURL = makeTempLedgerURL()
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        try FileManager.default.createDirectory(at: ledgerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{not-valid-json".utf8).write(to: ledgerURL)

        let backend = FakeProcessBackend()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let report = await supervisor.recoverOrphans()

        #expect(report.ledgerWasCorrupted == true)
        #expect(report.terminatedPIDs.isEmpty)
        let reloaded = ProcessLedgerStore(fileURL: ledgerURL).load()
        #expect(reloaded.corrupted == false && reloaded.entries.isEmpty)
    }

    @Test("每台设备 1 分钟内最多自动重启 3 次，第 4 次转手动恢复，过窗后重置")
    func enforcesPerDeviceRestartRateLimit() async throws {
        let ledgerURL = makeTempLedgerURL()
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let clock = ManualClock(initialNanoseconds: 1_000_000_000)
        let backend = FakeProcessBackend()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend, clock: clock, maxRestartsPerMinute: 3)

        let devA = UUID()
        let devB = UUID()
        let specA = ProcessLaunchSpec(role: .iPhoneBridge, deviceID: devA, sessionGeneration: 1, executablePath: "/usr/bin/true")
        let specB = ProcessLaunchSpec(role: .iPhoneBridge, deviceID: devB, sessionGeneration: 1, executablePath: "/usr/bin/true")

        for _ in 1...3 {
            _ = try await supervisor.spawn(specA, isAutomaticRestart: true)
        }

        // 第 4 次自动重启必须被限流阻断。
        await #expect(throws: ProcessSupervisorError.restartRateLimitExceeded(deviceID: devA)) {
            _ = try await supervisor.spawn(specA, isAutomaticRestart: true)
        }

        // 设备 B 独立计数，不受 A 限流影响。
        _ = try await supervisor.spawn(specB, isAutomaticRestart: true)

        // 推进超过 60 秒后，设备 A 恢复自动重启额度。
        clock.advance(seconds: 61)
        _ = try await supervisor.spawn(specA, isAutomaticRestart: true)
    }

    @Test("子进程 stderr 日志与文本/设备标识对象均严格脱敏")
    func redactsSensitiveIdentifiersPairingCodesAndTextPayloads() async throws {
        let ledgerURL = makeTempLedgerURL()
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let redactor = LogRedactor()
        let token = DeviceIdentityToken(verifiedIdentifier: "R5CT1234567890")
        redactor.registerIdentity(token)

        // 值类型自身描述不得泄露原文。
        #expect(!token.description.contains("R5CT1234567890"))
        #expect(!token.debugDescription.contains("R5CT1234567890"))
        let secretText = RedactedTextPayload("银行卡密码123456")
        #expect(!secretText.description.contains("银行卡密码"))
        #expect(secretText.description.contains("chars="))

        let timeline = EventTimeline(redactor: redactor)
        let backend = FakeProcessBackend()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend, timeline: timeline)

        let devID = UUID()
        let entry = try await supervisor.spawn(
            ProcessLaunchSpec(role: .iPhoneBridge, deviceID: devID, sessionGeneration: 1, executablePath: "/usr/bin/true")
        )
        let handle = try #require(backend.handle(for: entry.pid))
        handle.emitStderr("device=00008120-0011223344556677 serial=R5CT1234567890 pairing_code=849201 addr=192.168.1.42:37215 clipboard=机密文本")

        let events = timeline.events(for: devID)
        let message = try #require(events.last?.message)
        #expect(!message.contains("00008120-0011223344556677"))
        #expect(!message.contains("R5CT1234567890"))
        #expect(!message.contains("849201"))
        #expect(!message.contains("192.168.1.42:37215"))
        #expect(!message.contains("机密文本"))
    }
}
