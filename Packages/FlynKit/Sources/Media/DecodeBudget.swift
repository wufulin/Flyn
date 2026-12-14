import DeviceCore
import Foundation
import os

/// 单路视频流的解码与绘制开销指标（明确区分接收、解码与绘制，不把少绘制当作少解码）。
public struct StreamBudgetEntry: Sendable, Equatable {
    public let deviceID: UUID
    public var tier: QualityTier
    public var sourceSize: PixelSize
    public var decodeFPS: Int
    public var renderFPS: Int
    public var isVisible: Bool
    public var isActiveControlTarget: Bool

    public init(
        deviceID: UUID,
        tier: QualityTier,
        sourceSize: PixelSize,
        decodeFPS: Int,
        renderFPS: Int,
        isVisible: Bool = true,
        isActiveControlTarget: Bool = false
    ) {
        self.deviceID = deviceID
        self.tier = tier
        self.sourceSize = sourceSize
        self.decodeFPS = max(0, decodeFPS)
        self.renderFPS = isVisible ? max(0, renderFPS) : 0
        self.isVisible = isVisible
        self.isActiveControlTarget = isActiveControlTarget
    }

    /// 估算解码像素吞吐量（像素/秒），用于全局解码预算校验。
    public var estimatedDecodePixelsPerSecond: Int64 {
        Int64(max(0, sourceSize.width)) * Int64(max(0, sourceSize.height)) * Int64(decodeFPS)
    }

    /// 估算渲染像素吞吐量（像素/秒），不可见时绘制开销为 0，但解码开销仍独立计入预算。
    public var estimatedRenderPixelsPerSecond: Int64 {
        guard isVisible else { return 0 }
        return Int64(max(0, sourceSize.width)) * Int64(max(0, sourceSize.height)) * Int64(renderFPS)
    }
}

public enum DecodeBudgetDecision: Sendable, Equatable {
    case admitted(remainingStreams: Int, remainingPixelsPerSecond: Int64)
    case rejected(reason: String, activeStreamCount: Int, maxStreams: Int)
}

/// 全局解码预算控制器（ADR 0007）：
/// - 分别统计解码开销和绘制开销；
/// - 新增活动流超出预算时明确拒绝并告知容量，绝不悄悄降低正在操控设备的画质。
public final class DecodeBudget: Sendable {
    public let maxActiveStreams: Int
    public let maxDecodePixelsPerSecond: Int64

    private let lock: OSAllocatedUnfairLock<[UUID: StreamBudgetEntry]>

    public init(
        maxActiveStreams: Int = 16,
        maxDecodePixelsPerSecond: Int64 = 1_200_000_000
    ) {
        self.maxActiveStreams = max(1, maxActiveStreams)
        self.maxDecodePixelsPerSecond = max(1, maxDecodePixelsPerSecond)
        self.lock = OSAllocatedUnfairLock(initialState: [:])
    }

    public func admit(_ entry: StreamBudgetEntry) -> DecodeBudgetDecision {
        lock.withLock { entries in
            var projected = entries
            projected[entry.deviceID] = entry

            if projected.count > maxActiveStreams {
                return .rejected(
                    reason: "已达到当前解码路数上限（\(entries.count)/\(maxActiveStreams) 路），无法新增活动流，不会降低当前操控设备画质",
                    activeStreamCount: entries.count,
                    maxStreams: maxActiveStreams
                )
            }

            let totalDecodeCost = projected.values.reduce(Int64(0)) { $0 + $1.estimatedDecodePixelsPerSecond }
            if totalDecodeCost > maxDecodePixelsPerSecond {
                return .rejected(
                    reason: "新增活动流会超出当前解码像素预算，已拒绝开启并保留正在操控设备的画质",
                    activeStreamCount: entries.count,
                    maxStreams: maxActiveStreams
                )
            }

            entries = projected
            return .admitted(
                remainingStreams: maxActiveStreams - entries.count,
                remainingPixelsPerSecond: maxDecodePixelsPerSecond - totalDecodeCost
            )
        }
    }

    /// 调整可见性或绘制降频：只影响渲染开销，不虚减解码预算占用。
    public func updateVisibility(
        for deviceID: UUID,
        isVisible: Bool,
        renderFPS: Int
    ) {
        lock.withLock { entries in
            guard var entry = entries[deviceID] else { return }
            entry.isVisible = isVisible
            entry.renderFPS = isVisible ? max(0, renderFPS) : 0
            entries[deviceID] = entry
        }
    }

    public func release(deviceID: UUID) {
        lock.withLock { _ = $0.removeValue(forKey: deviceID) }
    }

    public func snapshot() -> (
        activeStreams: Int,
        totalDecodePixelsPerSecond: Int64,
        totalRenderPixelsPerSecond: Int64,
        entries: [StreamBudgetEntry]
    ) {
        lock.withLock { entries in
            let list = Array(entries.values)
            let decodeTotal = list.reduce(Int64(0)) { $0 + $1.estimatedDecodePixelsPerSecond }
            let renderTotal = list.reduce(Int64(0)) { $0 + $1.estimatedRenderPixelsPerSecond }
            return (list.count, decodeTotal, renderTotal, list)
        }
    }
}
