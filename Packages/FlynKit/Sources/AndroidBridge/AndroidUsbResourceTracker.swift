import DeviceCore
import Foundation
import os

/// Android USB 投屏相关资源类型（严格区分跨会话共享资源与单会话独占资源）。
public enum AndroidResourceKind: Sendable, Equatable, Hashable {
    case sharedAdbServer
    case sharedUsbDeviceTracker
    case sharedMetalDevice
    case remoteTemporaryJar
    case adbReverseTunnel
    case loopbackVideoSocket
    case scrcpyServerProcess
    case videoDecoderSession
    case custom(String)
}

/// 资源归属类别：
/// - `shared`：全局或跨会话共享资源，会话仅登记借用关系，退出会话时严禁释放或重启（如共享 `adb server`）；
/// - `sessionExclusive`：由特定 `(deviceID, generation)` 会话独占拥有，退出该代次会话时必须精确释放且仅释放一次。
public enum AndroidResourceOwnership: Sendable, Equatable, Hashable {
    case shared
    case sessionExclusive(owner: SessionKey)
}

/// 资源获取或借用登记记录（按时间顺序保存）。
public struct AndroidResourceAcquisitionRecord: Sendable, Equatable {
    public let sequence: UInt64
    public let resourceID: String
    public let kind: AndroidResourceKind
    public let label: String
    public let ownership: AndroidResourceOwnership
    public let borrowerOrOwner: SessionKey?
    public let timestampNanoseconds: UInt64

    public init(
        sequence: UInt64,
        resourceID: String,
        kind: AndroidResourceKind,
        label: String,
        ownership: AndroidResourceOwnership,
        borrowerOrOwner: SessionKey?,
        timestampNanoseconds: UInt64
    ) {
        self.sequence = sequence
        self.resourceID = resourceID
        self.kind = kind
        self.label = label
        self.ownership = ownership
        self.borrowerOrOwner = borrowerOrOwner
        self.timestampNanoseconds = timestampNanoseconds
    }
}

/// 资源实际释放调用记录（保留完整调用顺序与次数，不使用集合去重掩盖重复释放）。
public struct AndroidResourceReleaseCall: Sendable, Equatable {
    public let sequence: UInt64
    public let resourceID: String
    public let kind: AndroidResourceKind
    public let ownerSession: SessionKey
    public let releasedAtNanoseconds: UInt64

    public init(
        sequence: UInt64,
        resourceID: String,
        kind: AndroidResourceKind,
        ownerSession: SessionKey,
        releasedAtNanoseconds: UInt64
    ) {
        self.sequence = sequence
        self.resourceID = resourceID
        self.kind = kind
        self.ownerSession = ownerSession
        self.releasedAtNanoseconds = releasedAtNanoseconds
    }
}

/// 被拦截的异常/越权释放尝试原因（归属不明、跨代次误释放、共享资源保护或重复释放）。
public enum AndroidBlockedReleaseReason: Sendable, Equatable {
    case unknownResource
    case sharedResourceProtected
    case ownerMismatch(actualOwner: SessionKey, requestedBy: SessionKey)
    case alreadyReleased(owner: SessionKey)
}

/// 被拦截的资源释放审计记录。
public struct AndroidBlockedResourceReleaseRecord: Sendable, Equatable {
    public let resourceID: String
    public let requestedBy: SessionKey?
    public let reason: AndroidBlockedReleaseReason
    public let timestampNanoseconds: UInt64
}

public enum AndroidResourceError: Error, Sendable, Equatable {
    case duplicateExclusiveResourceID(String)
    case sharedResourceNotFound(String)
    case resourceUnavailable(String)
    case ownershipConflict(String)
}

/// 单项受管资源的实时状态快照。
public struct AndroidManagedResourceSnapshot: Sendable, Equatable {
    public let resourceID: String
    public let kind: AndroidResourceKind
    public let label: String
    public let ownership: AndroidResourceOwnership
    public let isAvailable: Bool
    public let activeBorrowers: Set<SessionKey>
    public let releaseCount: Int
    public let usageCount: Int
}

/// Android USB 投屏资源归属与生命周期账本（PM ⑤ / AC-05 / 风险 4 防护）。
///
/// 核心不变量：
/// 1. 获取资源时按 `SessionKey(deviceID, generation)` 登记独占归属或共享借用；
/// 2. 退出指定会话代次时仅解除其对共享资源的借用引用，严格保留共享资源（绝不重启或关闭共享 `adb server`）及其他活跃会话的资源；
/// 3. 按逐笔有序数组 `releaseCallLog` 记录每一次真实释放调用（禁止仅用 Set 去重掩盖重复释放）；
/// 4. 释放前逐笔核对归属，归属不明、归属新代次或其他设备会话时立即阻断该次释放并留存审计记录。
public final class AndroidUsbResourceTracker: @unchecked Sendable {
    public static let defaultSharedAdbServerID = "shared.adb-server"
    public static let defaultSharedUsbTrackerID = "shared.usb-device-tracker"
    public static let defaultSharedMetalDeviceID = "shared.metal-device"

    private struct Entry {
        let resourceID: String
        let kind: AndroidResourceKind
        let label: String
        let ownership: AndroidResourceOwnership
        var isAvailable: Bool
        var activeBorrowers: Set<SessionKey>
        var releaseCount: Int
        var usageCount: Int
        var onRelease: (@Sendable () -> Void)?
    }

    private struct State {
        var entriesByID: [String: Entry] = [:]
        var orderedIDs: [String] = []
        var presetExclusiveOwnership: [String: SessionKey] = [:]
        var nextAcquisitionSeq: UInt64 = 1
        var nextReleaseSeq: UInt64 = 1
        var acquisitionLog: [AndroidResourceAcquisitionRecord] = []
        var releaseCallLog: [AndroidResourceReleaseCall] = []
        var blockedReleaseLog: [AndroidBlockedResourceReleaseRecord] = []
    }

    private let clock: any MonotonicClock
    private let lock: OSAllocatedUnfairLock<State>

    public init(
        registerDefaultSharedResources: Bool = true,
        clock: any MonotonicClock = SystemMonotonicClock()
    ) {
        self.clock = clock
        self.lock = OSAllocatedUnfairLock(initialState: State())
        if registerDefaultSharedResources {
            registerSharedResource(
                id: Self.defaultSharedAdbServerID,
                kind: .sharedAdbServer,
                label: "共享 ADB Server 连接"
            )
            registerSharedResource(
                id: Self.defaultSharedUsbTrackerID,
                kind: .sharedUsbDeviceTracker,
                label: "共享 USB 设备跟踪通道"
            )
            registerSharedResource(
                id: Self.defaultSharedMetalDeviceID,
                kind: .sharedMetalDevice,
                label: "共享 Metal GPU 渲染设备"
            )
        }
    }

    /// 登记一项跨会话共享资源（幂等）。
    public func registerSharedResource(
        id: String,
        kind: AndroidResourceKind,
        label: String,
        onRelease: (@Sendable () -> Void)? = nil
    ) {
        let now = clock.nowNanoseconds()
        lock.withLock { state in
            if let existing = state.entriesByID[id] {
                guard existing.ownership == .shared else { return }
                return
            }
            let entry = Entry(
                resourceID: id,
                kind: kind,
                label: label,
                ownership: .shared,
                isAvailable: true,
                activeBorrowers: [],
                releaseCount: 0,
                usageCount: 0,
                onRelease: onRelease
            )
            state.entriesByID[id] = entry
            state.orderedIDs.append(id)
            let seq = state.nextAcquisitionSeq
            state.nextAcquisitionSeq &+= 1
            state.acquisitionLog.append(
                AndroidResourceAcquisitionRecord(
                    sequence: seq,
                    resourceID: id,
                    kind: kind,
                    label: label,
                    ownership: .shared,
                    borrowerOrOwner: nil,
                    timestampNanoseconds: now
                )
            )
        }
    }

    /// 预设某项独占资源的预期会话归属（供离线复验在启动前注入预设清单并核对归属一致性）。
    public func presetExclusiveOwnership(resourceID: String, expectedOwner: SessionKey) {
        lock.withLock { state in
            state.presetExclusiveOwnership[resourceID] = expectedOwner
        }
    }

    /// 为指定会话代次登记借用一项共享资源。
    public func borrowSharedResource(id: String, by session: SessionKey) throws {
        let now = clock.nowNanoseconds()
        try lock.withLock { state in
            guard var entry = state.entriesByID[id], entry.ownership == .shared else {
                throw AndroidResourceError.sharedResourceNotFound(id)
            }
            guard entry.isAvailable else {
                throw AndroidResourceError.resourceUnavailable(id)
            }
            entry.activeBorrowers.insert(session)
            state.entriesByID[id] = entry
            let seq = state.nextAcquisitionSeq
            state.nextAcquisitionSeq &+= 1
            state.acquisitionLog.append(
                AndroidResourceAcquisitionRecord(
                    sequence: seq,
                    resourceID: id,
                    kind: entry.kind,
                    label: entry.label,
                    ownership: .shared,
                    borrowerOrOwner: session,
                    timestampNanoseconds: now
                )
            )
        }
    }

    /// 为指定会话代次登记获取一项独占资源（若预设了归属但请求会话不一致，直接拒绝）。
    public func acquireExclusiveResource(
        id: String,
        kind: AndroidResourceKind,
        label: String,
        owner: SessionKey,
        onRelease: (@Sendable () -> Void)? = nil
    ) throws {
        let now = clock.nowNanoseconds()
        try lock.withLock { state in
            if let presetOwner = state.presetExclusiveOwnership[id], presetOwner != owner {
                throw AndroidResourceError.ownershipConflict(id)
            }
            if state.entriesByID[id] != nil {
                throw AndroidResourceError.duplicateExclusiveResourceID(id)
            }
            let ownership = AndroidResourceOwnership.sessionExclusive(owner: owner)
            let entry = Entry(
                resourceID: id,
                kind: kind,
                label: label,
                ownership: ownership,
                isAvailable: true,
                activeBorrowers: [],
                releaseCount: 0,
                usageCount: 0,
                onRelease: onRelease
            )
            state.entriesByID[id] = entry
            state.orderedIDs.append(id)
            let seq = state.nextAcquisitionSeq
            state.nextAcquisitionSeq &+= 1
            state.acquisitionLog.append(
                AndroidResourceAcquisitionRecord(
                    sequence: seq,
                    resourceID: id,
                    kind: kind,
                    label: label,
                    ownership: ownership,
                    borrowerOrOwner: owner,
                    timestampNanoseconds: now
                )
            )
        }
    }

    /// 按获取顺序返回指定会话代次独占拥有的全部资源 ID。
    public func ownedResourceIDs(for session: SessionKey) -> [String] {
        lock.withLock { state in
            state.orderedIDs.filter { id in
                guard let entry = state.entriesByID[id] else { return false }
                return entry.ownership == .sessionExclusive(owner: session)
            }
        }
    }

    /// 返回指定会话当前借用的全部共享资源 ID。
    public func borrowedSharedResourceIDs(for session: SessionKey) -> [String] {
        lock.withLock { state in
            state.orderedIDs.filter { id in
                guard let entry = state.entriesByID[id], entry.ownership == .shared else { return false }
                return entry.activeBorrowers.contains(session)
            }
        }
    }

    /// 退出或失效指定会话代次时，释放且仅释放该会话代次独占拥有的资源，并解除其对共享资源的借用。
    @discardableResult
    public func releaseResourcesOwned(by session: SessionKey) -> [AndroidResourceReleaseCall] {
        let now = clock.nowNanoseconds()
        let (releasedThisPass, pendingCallbacks) = lock.withLock { state -> ([AndroidResourceReleaseCall], [@Sendable () -> Void]) in
            var released: [AndroidResourceReleaseCall] = []
            var callbacks: [@Sendable () -> Void] = []

            for id in state.orderedIDs {
                guard var entry = state.entriesByID[id] else { continue }
                switch entry.ownership {
                case .shared:
                    if entry.activeBorrowers.contains(session) {
                        entry.activeBorrowers.remove(session)
                        state.entriesByID[id] = entry
                    }
                case .sessionExclusive(let owner):
                    guard owner == session else { continue }
                    guard entry.isAvailable else {
                        // 已释放的资源绝不二次调用底层释放回调，并记录重复释放拦截审计。
                        state.blockedReleaseLog.append(
                            AndroidBlockedResourceReleaseRecord(
                                resourceID: id,
                                requestedBy: session,
                                reason: .alreadyReleased(owner: owner),
                                timestampNanoseconds: now
                            )
                        )
                        continue
                    }
                    entry.isAvailable = false
                    entry.releaseCount += 1
                    let cb = entry.onRelease
                    entry.onRelease = nil
                    state.entriesByID[id] = entry

                    let seq = state.nextReleaseSeq
                    state.nextReleaseSeq &+= 1
                    let call = AndroidResourceReleaseCall(
                        sequence: seq,
                        resourceID: id,
                        kind: entry.kind,
                        ownerSession: session,
                        releasedAtNanoseconds: now
                    )
                    state.releaseCallLog.append(call)
                    released.append(call)
                    if let cb {
                        callbacks.append(cb)
                    }
                }
            }
            return (released, callbacks)
        }

        for callback in pendingCallbacks {
            callback()
        }
        return releasedThisPass
    }

    /// 针对单个资源 ID 的受控释放入口：释放前强制核对归属，归属不明、共享资源或归属其他代次/会话时立即停止并记录。
    @discardableResult
    public func releaseSingleResourceIfOwned(id: String, requestedBy session: SessionKey) -> Bool {
        let now = clock.nowNanoseconds()
        let (didRelease, callbackToRun) = lock.withLock { state -> (Bool, (@Sendable () -> Void)?) in
            guard var entry = state.entriesByID[id] else {
                state.blockedReleaseLog.append(
                    AndroidBlockedResourceReleaseRecord(
                        resourceID: id,
                        requestedBy: session,
                        reason: .unknownResource,
                        timestampNanoseconds: now
                    )
                )
                return (false, nil)
            }

            switch entry.ownership {
            case .shared:
                state.blockedReleaseLog.append(
                    AndroidBlockedResourceReleaseRecord(
                        resourceID: id,
                        requestedBy: session,
                        reason: .sharedResourceProtected,
                        timestampNanoseconds: now
                    )
                )
                return (false, nil)

            case .sessionExclusive(let actualOwner):
                guard actualOwner == session else {
                    state.blockedReleaseLog.append(
                        AndroidBlockedResourceReleaseRecord(
                            resourceID: id,
                            requestedBy: session,
                            reason: .ownerMismatch(actualOwner: actualOwner, requestedBy: session),
                            timestampNanoseconds: now
                        )
                    )
                    return (false, nil)
                }
                guard entry.isAvailable else {
                    state.blockedReleaseLog.append(
                        AndroidBlockedResourceReleaseRecord(
                            resourceID: id,
                            requestedBy: session,
                            reason: .alreadyReleased(owner: actualOwner),
                            timestampNanoseconds: now
                        )
                    )
                    return (false, nil)
                }

                entry.isAvailable = false
                entry.releaseCount += 1
                let cb = entry.onRelease
                entry.onRelease = nil
                state.entriesByID[id] = entry

                let seq = state.nextReleaseSeq
                state.nextReleaseSeq &+= 1
                state.releaseCallLog.append(
                    AndroidResourceReleaseCall(
                        sequence: seq,
                        resourceID: id,
                        kind: entry.kind,
                        ownerSession: session,
                        releasedAtNanoseconds: now
                    )
                )
                return (true, cb)
            }
        }

        callbackToRun?()
        return didRelease
    }

    /// 验证指定资源当前仍处于可用状态并记录一次有效使用（若已被释放则抛出 `.resourceUnavailable`）。
    @discardableResult
    public func useResource(id: String) throws -> Int {
        try lock.withLock { state in
            guard var entry = state.entriesByID[id], entry.isAvailable else {
                throw AndroidResourceError.resourceUnavailable(id)
            }
            entry.usageCount += 1
            state.entriesByID[id] = entry
            return entry.usageCount
        }
    }

    public func snapshot(for id: String) -> AndroidManagedResourceSnapshot? {
        lock.withLock { state in
            guard let entry = state.entriesByID[id] else { return nil }
            return AndroidManagedResourceSnapshot(
                resourceID: entry.resourceID,
                kind: entry.kind,
                label: entry.label,
                ownership: entry.ownership,
                isAvailable: entry.isAvailable,
                activeBorrowers: entry.activeBorrowers,
                releaseCount: entry.releaseCount,
                usageCount: entry.usageCount
            )
        }
    }

    public var allSnapshots: [AndroidManagedResourceSnapshot] {
        lock.withLock { state in
            state.orderedIDs.compactMap { id in
                guard let entry = state.entriesByID[id] else { return nil }
                return AndroidManagedResourceSnapshot(
                    resourceID: entry.resourceID,
                    kind: entry.kind,
                    label: entry.label,
                    ownership: entry.ownership,
                    isAvailable: entry.isAvailable,
                    activeBorrowers: entry.activeBorrowers,
                    releaseCount: entry.releaseCount,
                    usageCount: entry.usageCount
                )
            }
        }
    }

    public var acquisitionLog: [AndroidResourceAcquisitionRecord] {
        lock.withLock { $0.acquisitionLog }
    }

    public var releaseCallLog: [AndroidResourceReleaseCall] {
        lock.withLock { $0.releaseCallLog }
    }

    public var blockedReleaseLog: [AndroidBlockedResourceReleaseRecord] {
        lock.withLock { $0.blockedReleaseLog }
    }
}
