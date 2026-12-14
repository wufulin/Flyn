import CoreGraphics
import CoreImage
import CoreVideo
import DeviceCore
import Foundation
import os

/// 可跨线程安全交接的不可变解码帧包（ADR 0006：视频热路径通过加锁槽位直接交接给渲染器与截图，不经过 actor）。
public final class PresentedFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    public let snapshot: FrameSnapshot
    public let formatGeneration: UInt64

    public init(
        pixelBuffer: CVPixelBuffer,
        snapshot: FrameSnapshot,
        formatGeneration: UInt64
    ) {
        self.pixelBuffer = pixelBuffer
        self.snapshot = snapshot
        self.formatGeneration = formatGeneration
    }
}

/// 单台设备的最新帧槽位：只保留最新可展示的像素缓冲，拒绝旧会话代次或旧格式代次的回调覆盖新帧。
public final class LatestFrameSlot: @unchecked Sendable {
    private struct SlotState {
        var latest: PresentedFrame?
        var activeSessionGeneration: UInt64 = 0
        var activeFormatGeneration: UInt64 = 0
        var droppedStaleFrameCount: UInt64 = 0
        var acceptedFrameCount: UInt64 = 0
        var isPausedForVisibility: Bool = false
        var timingMetrics: FrameTimingMetrics = FrameTimingMetrics()
        var lastPresentedReceipt: PresentationReceipt?
    }

    public let deviceID: UUID
    private let lock: OSAllocatedUnfairLock<SlotState>
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let onFrameAvailableLock: OSAllocatedUnfairLock<(@Sendable (FrameSnapshot) -> Void)?>

    public init(deviceID: UUID) {
        self.deviceID = deviceID
        self.lock = OSAllocatedUnfairLock(initialState: SlotState())
        self.onFrameAvailableLock = OSAllocatedUnfairLock(initialState: nil)
    }

    public func setOnFrameAvailable(_ handler: (@Sendable (FrameSnapshot) -> Void)?) {
        onFrameAvailableLock.withLock { $0 = handler }
    }

    /// 切换会话或重建解码器时推进代次水位线，旧回调将无法再覆盖槽位。
    public func advanceWatermark(
        sessionGeneration: UInt64,
        formatGeneration: UInt64,
        clearExistingFrame: Bool = false
    ) {
        lock.withLock { state in
            if sessionGeneration > state.activeSessionGeneration {
                state.activeSessionGeneration = sessionGeneration
                state.activeFormatGeneration = formatGeneration
            } else if sessionGeneration == state.activeSessionGeneration && formatGeneration > state.activeFormatGeneration {
                state.activeFormatGeneration = formatGeneration
            }
            if clearExistingFrame {
                state.latest = nil
            }
        }
    }

    /// 尝试发布一帧。若帧所属会话代次或格式代次落后于当前水位线，直接丢弃并返回 false。
    @discardableResult
    public func publish(_ frame: PresentedFrame) -> Bool {
        let accepted = lock.withLock { state -> Bool in
            guard frame.snapshot.session.deviceID == deviceID else {
                state.droppedStaleFrameCount &+= 1
                return false
            }
            if frame.snapshot.session.generation < state.activeSessionGeneration {
                state.droppedStaleFrameCount &+= 1
                return false
            }
            if frame.snapshot.session.generation == state.activeSessionGeneration &&
                frame.formatGeneration < state.activeFormatGeneration {
                state.droppedStaleFrameCount &+= 1
                return false
            }
            if let existing = state.latest,
               existing.snapshot.session.generation == frame.snapshot.session.generation,
               existing.formatGeneration == frame.formatGeneration,
               frame.snapshot.frameID < existing.snapshot.frameID {
                state.droppedStaleFrameCount &+= 1
                return false
            }

            state.activeSessionGeneration = frame.snapshot.session.generation
            state.activeFormatGeneration = frame.formatGeneration
            state.latest = frame
            state.acceptedFrameCount &+= 1
            state.timingMetrics.generatedFrameCount &+= 1
            state.timingMetrics.lastGeneratedAtNanoseconds = frame.snapshot.receivedAtNanoseconds
            return true
        }

        if accepted, let handler = onFrameAvailableLock.withLock({ $0 }) {
            handler(frame.snapshot)
        }
        return accepted
    }

    public func readLatest() -> PresentedFrame? {
        lock.withLock { $0.latest }
    }

    public func setRenderingPaused(_ paused: Bool) {
        lock.withLock { $0.isPausedForVisibility = paused }
    }

    public var isRenderingPaused: Bool {
        lock.withLock { $0.isPausedForVisibility }
    }

    public var statistics: (accepted: UInt64, droppedStale: UInt64) {
        lock.withLock { ($0.acceptedFrameCount, $0.droppedStaleFrameCount) }
    }

    /// 仅由真实绘制/上屏呈现路径调用，单独记录上屏时间与延迟，绝不在生产帧时提前写入。
    public func recordPresented(_ receipt: PresentationReceipt) {
        lock.withLock { state in
            guard receipt.binding.deviceID == deviceID else {
                state.timingMetrics.rejectedPresentationReceiptCount &+= 1
                return
            }
            if let lastPresented = state.timingMetrics.lastPresentedAtNanoseconds,
               receipt.presentedAtNanoseconds < lastPresented {
                state.timingMetrics.rejectedPresentationReceiptCount &+= 1
                return
            }
            state.lastPresentedReceipt = receipt
            state.timingMetrics.presentedFrameCount &+= 1
            state.timingMetrics.lastPresentedAtNanoseconds = receipt.presentedAtNanoseconds
            state.timingMetrics.lastPresentLatencyNanoseconds = receipt.presentationLatencyNanoseconds
        }
    }

    public var timingMetrics: FrameTimingMetrics {
        lock.withLock { $0.timingMetrics }
    }

    public var lastPresentedReceipt: PresentationReceipt? {
        lock.withLock { $0.lastPresentedReceipt }
    }

    /// 截图与放大镜读取与当前渲染纹理完全一致的帧版本（仅在内存中生成 CGImage，不落盘）。
    public func captureCGImage() -> (image: CGImage, snapshot: FrameSnapshot)? {
        guard let frame = readLatest() else { return nil }
        let ciImage = CIImage(cvPixelBuffer: frame.pixelBuffer)
        let extent = ciImage.extent
        guard extent.width > 0, extent.height > 0,
              let cgImage = ciContext.createCGImage(ciImage, from: extent) else {
            return nil
        }
        return (cgImage, frame.snapshot)
    }
}
