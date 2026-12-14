import Foundation
import os

/// 日志脱敏器：确保设备标识（UDID、ADB 序列号）、配对码、剪贴板与输入内容绝不写入日志或事件时间线。
public final class LogRedactor: Sendable {
    private let secretsLock: OSAllocatedUnfairLock<Set<String>>

    public init(knownSecrets: [String] = []) {
        let filtered = Set(knownSecrets.filter { $0.count >= 4 })
        self.secretsLock = OSAllocatedUnfairLock(initialState: filtered)
    }

    public func registerSecret(_ value: String) {
        guard value.count >= 4 else { return }
        secretsLock.withLock { _ = $0.insert(value) }
    }

    public func registerIdentity(_ token: DeviceIdentityToken) {
        registerSecret(token.unsafeRawValue)
    }

    public func redact(_ raw: String) -> String {
        var result = raw

        // 1. 显式登记的敏感标识（按长度降序，避免短子串抢先替换）。
        let secrets = secretsLock.withLock { Array($0) }.sorted { $0.count > $1.count }
        for secret in secrets where !secret.isEmpty {
            result = result.replacingOccurrences(of: secret, with: "[已脱敏标识]")
        }

        // 2. iPhone UDID 格式：8-16 hex（新版）与 40 hex（旧版）。
        result = replaceRegex(
            in: result,
            pattern: #"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}\b"#,
            with: "[已脱敏UDID]"
        )
        result = replaceRegex(
            in: result,
            pattern: #"\b[0-9A-Fa-f]{40}\b"#,
            with: "[已脱敏UDID]"
        )

        // 3. 常见配对码、验证码、剪贴板、输入文本键值对。
        result = replaceRegex(
            in: result,
            pattern: #"(?i)(pair(?:ing)?[-_ ]?code|pin|passcode|token|secret|clipboard|text|input)\s*[:=]\s*[^\s,;]+"#,
            with: "$1=[已脱敏]"
        )

        // 4. ADB 无线配对/连接目标串中的 IPv4:Port。
        result = replaceRegex(
            in: result,
            pattern: #"\b(?:\d{1,3}\.){3}\d{1,3}:\d{2,5}\b"#,
            with: "[已脱敏地址]"
        )

        return result
    }

    private func replaceRegex(in text: String, pattern: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}

/// 事件时间线条目（所有消息均已脱敏）。
public struct TimelineEvent: Sendable, Equatable, Identifiable {
    public enum Level: String, Sendable, Codable {
        case info
        case warning
        case error
    }

    public let id: UUID
    public let sequence: UInt64
    public let timestampNanoseconds: UInt64
    public let deviceID: UUID?
    public let sessionGeneration: UInt64?
    public let category: String
    public let level: Level
    public let message: String

    public init(
        id: UUID = UUID(),
        sequence: UInt64 = 0,
        timestampNanoseconds: UInt64,
        deviceID: UUID? = nil,
        sessionGeneration: UInt64? = nil,
        category: String,
        level: Level,
        message: String
    ) {
        self.id = id
        self.sequence = sequence
        self.timestampNanoseconds = timestampNanoseconds
        self.deviceID = deviceID
        self.sessionGeneration = sessionGeneration
        self.category = category
        self.level = level
        self.message = message
    }
}

/// 线程安全的脱敏事件时间线，有界环形缓存避免长时间运行内存无限增长。
public final class EventTimeline: Sendable {
    private struct StorageState {
        var nextSequence: UInt64 = 0
        var events: [TimelineEvent] = []
    }

    private let capacity: Int
    private let redactor: LogRedactor
    private let clock: any MonotonicClock
    private let storage: OSAllocatedUnfairLock<StorageState>

    public init(
        capacity: Int = 500,
        redactor: LogRedactor = LogRedactor(),
        clock: any MonotonicClock = SystemMonotonicClock()
    ) {
        self.capacity = max(1, capacity)
        self.redactor = redactor
        self.clock = clock
        self.storage = OSAllocatedUnfairLock(initialState: StorageState())
    }

    @discardableResult
    public func record(
        deviceID: UUID? = nil,
        sessionGeneration: UInt64? = nil,
        category: String,
        level: TimelineEvent.Level = .info,
        message: String
    ) -> TimelineEvent {
        let sanitized = redactor.redact(message)
        let timestamp = clock.nowNanoseconds()
        return storage.withLock { state in
            state.nextSequence &+= 1
            let event = TimelineEvent(
                sequence: state.nextSequence,
                timestampNanoseconds: timestamp,
                deviceID: deviceID,
                sessionGeneration: sessionGeneration,
                category: category,
                level: level,
                message: sanitized
            )
            state.events.append(event)
            if state.events.count > capacity {
                state.events.removeFirst(state.events.count - capacity)
            }
            return event
        }
    }

    public func events(for deviceID: UUID? = nil) -> [TimelineEvent] {
        storage.withLock { state in
            guard let deviceID else { return state.events }
            return state.events.filter { $0.deviceID == deviceID }
        }
    }
}
