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
    public let visualOrientation: VideoOrientation

    public init(
        pixelBuffer: CVPixelBuffer,
        snapshot: FrameSnapshot,
        formatGeneration: UInt64,
        visualOrientation: VideoOrientation? = nil
    ) {
        self.pixelBuffer = pixelBuffer
        self.snapshot = snapshot
        self.formatGeneration = formatGeneration
        self.visualOrientation = visualOrientation ?? snapshot.orientation
    }
}

/// 单台设备的最新帧槽位：只保留最新可展示的像素缓冲，拒绝旧会话代次或旧格式代次的回调覆盖新帧。
public final class LatestFrameSlot: @unchecked Sendable {
    private struct UniquePresentationKey: Equatable {
        var sessionGeneration: UInt64
        var binding: SurfaceBindingKey
        var frameID: UInt64
    }

    private struct SlotState {
        var latest: PresentedFrame?
        var activeSessionGeneration: UInt64 = 0
        var activeFormatGeneration: UInt64 = 0
        var lastSeenFrameIDInActiveGeneration: UInt64 = 0
        var minimumFrameIDInActiveGeneration: UInt64 = 0
        var droppedStaleFrameCount: UInt64 = 0
        var acceptedFrameCount: UInt64 = 0
        var isPausedForVisibility: Bool = false
        var isFrozenForDisconnect: Bool = false
        var timingMetrics: FrameTimingMetrics = FrameTimingMetrics()
        var lastPresentedReceipt: PresentationReceipt?
        var lastAcceptedPresentationKey: UniquePresentationKey?
    }

    private struct FrameAvailableHandlerBox: Sendable {
        var handler: (@Sendable (FrameSnapshot) -> Void)?
    }

    public let deviceID: UUID
    private let lock: OSAllocatedUnfairLock<SlotState>
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    /// 必须用具体值类型包装闭包，避免 `OSAllocatedUnfairLock<Closure?>` 在高频 `withLock` 中层层叠加 Swift 函数重抽象 thunk 导致释放时栈溢出。
    private let onFrameAvailableLock: OSAllocatedUnfairLock<FrameAvailableHandlerBox>

    public init(deviceID: UUID) {
        self.deviceID = deviceID
        self.lock = OSAllocatedUnfairLock(initialState: SlotState())
        self.onFrameAvailableLock = OSAllocatedUnfairLock(initialState: FrameAvailableHandlerBox())
    }

    public func setOnFrameAvailable(_ handler: (@Sendable (FrameSnapshot) -> Void)?) {
        let previous = onFrameAvailableLock.withLock { box -> (@Sendable (FrameSnapshot) -> Void)? in
            let old = box.handler
            box.handler = handler
            return old
        }
        _ = previous
    }

    /// 切换会话或重建解码器时推进代次水位线，旧回调将无法再覆盖槽位。
    /// 清屏操作按代次作用域限定：绝不允许旧代次的延迟清屏误清已进入槽位的新代次帧。
    public func advanceWatermark(
        sessionGeneration: UInt64,
        formatGeneration: UInt64,
        clearExistingFrame: Bool = false
    ) {
        lock.withLock { state in
            if sessionGeneration > state.activeSessionGeneration {
                state.activeSessionGeneration = sessionGeneration
                state.activeFormatGeneration = formatGeneration
                state.lastSeenFrameIDInActiveGeneration = 0
                state.minimumFrameIDInActiveGeneration = 0
            } else if sessionGeneration == state.activeSessionGeneration && formatGeneration > state.activeFormatGeneration {
                state.activeFormatGeneration = formatGeneration
            }
            if clearExistingFrame,
               let existing = state.latest,
               existing.snapshot.session.generation <= sessionGeneration {
                state.latest = nil
            }
        }
    }

    /// 窗口关闭或重开时清空当前缓存帧并推进同代次最小帧号门槛：
    /// 新帧到达前 `readLatest()` 严格保持 `nil`（不显示关闭前的旧画面），并丢弃关窗前迟到的旧帧。
    public func clearForWindowCloseOrReopen() {
        lock.withLock { state in
            let baseline = max(state.lastSeenFrameIDInActiveGeneration, state.latest?.snapshot.frameID ?? 0)
            if baseline > 0 || state.latest != nil {
                state.minimumFrameIDInActiveGeneration = max(state.minimumFrameIDInActiveGeneration, baseline &+ 1)
            }
            state.latest = nil
            state.lastPresentedReceipt = nil
            state.lastAcceptedPresentationKey = nil
        }
    }

    /// 使指定会话代次（及更早代次）原子失效并清除其已呈现/待显示画面：
    /// 1. 先将最低有效代次水位线推进至 `invalidatedGeneration + 1`，阻断一切已通过上游接收检查但尚未提交显示的旧帧回调；
    /// 2. 仅当槽位当前帧代次 `<= invalidatedGeneration` 时清空画面，确保旧会话延迟清屏绝不误清已恢复的新会话画面。
    public func invalidateSession(throughGeneration invalidatedGeneration: UInt64) {
        lock.withLock { state in
            let nextMinGeneration = invalidatedGeneration &+ 1
            if nextMinGeneration > state.activeSessionGeneration {
                state.activeSessionGeneration = nextMinGeneration
                state.activeFormatGeneration = 0
                state.lastSeenFrameIDInActiveGeneration = 0
                state.minimumFrameIDInActiveGeneration = 0
                state.lastPresentedReceipt = nil
                state.lastAcceptedPresentationKey = nil
                state.isFrozenForDisconnect = false
            }
            if let existing = state.latest,
               existing.snapshot.session.generation <= invalidatedGeneration {
                state.latest = nil
                state.isFrozenForDisconnect = false
            }
        }
    }

    /// 当前槽位允许接收与显示的最低有效会话代次水位线。
    public var minimumAcceptedSessionGeneration: UInt64 {
        lock.withLock { $0.activeSessionGeneration }
    }

    /// 尝试发布一帧。若帧所属会话代次、格式代次或窗口重开帧号门槛落后于当前水位线，直接丢弃并返回 false。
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
            if frame.snapshot.session.generation > state.activeSessionGeneration {
                state.lastSeenFrameIDInActiveGeneration = 0
                state.minimumFrameIDInActiveGeneration = 0
            }
            if frame.snapshot.session.generation == state.activeSessionGeneration {
                if frame.formatGeneration < state.activeFormatGeneration {
                    state.droppedStaleFrameCount &+= 1
                    return false
                }
                if frame.snapshot.frameID < state.minimumFrameIDInActiveGeneration {
                    state.droppedStaleFrameCount &+= 1
                    return false
                }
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
            state.lastSeenFrameIDInActiveGeneration = max(state.lastSeenFrameIDInActiveGeneration, frame.snapshot.frameID)
            state.latest = frame
            state.acceptedFrameCount &+= 1
            state.timingMetrics.generatedFrameCount &+= 1
            state.timingMetrics.lastGeneratedAtNanoseconds = frame.snapshot.receivedAtNanoseconds
            return true
        }

        if accepted, let handler = onFrameAvailableLock.withLock({ $0.handler }) {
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

    /// 模拟掉线或故障冻结期间标记槽位冻结：允许保留最后一帧画面，但渲染器不得继续为旧代次上报回执或虚增统计。
    public func setFrozenForDisconnect(_ frozen: Bool) {
        lock.withLock { $0.isFrozenForDisconnect = frozen }
    }

    public var isFrozenForDisconnect: Bool {
        lock.withLock { $0.isFrozenForDisconnect }
    }

    public var statistics: (accepted: UInt64, droppedStale: UInt64) {
        lock.withLock { ($0.acceptedFrameCount, $0.droppedStaleFrameCount) }
    }

    /// 在 GPU 提交 `commandBuffer.present(drawable)` 时记录提交时间（独立于 `producedAt` 与真实显示 `presentedAt`）。
    public func recordSubmitted(
        frameID: UInt64,
        producedAtNanoseconds: UInt64,
        submittedAtNanoseconds: UInt64
    ) {
        lock.withLock { state in
            guard submittedAtNanoseconds >= producedAtNanoseconds else { return }
            state.timingMetrics.submittedFrameCount &+= 1
            state.timingMetrics.lastSubmittedAtNanoseconds = submittedAtNanoseconds
            state.timingMetrics.lastSubmitLatencyNanoseconds = submittedAtNanoseconds - producedAtNanoseconds
            if let existing = state.latest, existing.snapshot.frameID == frameID {
                state.latest = PresentedFrame(
                    pixelBuffer: existing.pixelBuffer,
                    snapshot: existing.snapshot.withPresentationTimestamps(
                        submittedAtNanoseconds: submittedAtNanoseconds,
                        presentedAtNanoseconds: existing.snapshot.presentedAtNanoseconds
                    ),
                    formatGeneration: existing.formatGeneration,
                    visualOrientation: existing.visualOrientation
                )
            }
        }
    }

    /// 仅由真实绘制/上屏呈现路径调用：
    /// - 严格校验 `presentedAtNanoseconds`（来自 `MTLDrawable.presentedTime`），为 `nil` 时明确拒绝而不伪造上屏时间；
    /// - 按 `(session.generation, binding, frameID)` 去重，防止 30fps 重绘同一 15fps 帧虚增 `presentedFrameCount`。
    @discardableResult
    public func recordPresented(_ receipt: PresentationReceipt) -> Bool {
        lock.withLock { state in
            guard receipt.binding.deviceID == deviceID else {
                state.timingMetrics.rejectedPresentationReceiptCount &+= 1
                return false
            }
            guard let presentedAt = receipt.presentedAtNanoseconds,
                  presentedAt > 0,
                  presentedAt >= receipt.producedAtNanoseconds else {
                state.timingMetrics.missingDisplayTimestampReceiptCount &+= 1
                state.timingMetrics.rejectedPresentationReceiptCount &+= 1
                return false
            }
            if let submittedAt = receipt.submittedAtNanoseconds,
               submittedAt < receipt.producedAtNanoseconds {
                state.timingMetrics.rejectedPresentationReceiptCount &+= 1
                return false
            }
            let uniqueKey = UniquePresentationKey(
                sessionGeneration: receipt.session.generation,
                binding: receipt.binding,
                frameID: receipt.frameID
            )
            if state.lastAcceptedPresentationKey == uniqueKey {
                state.timingMetrics.duplicatePresentationReceiptCount &+= 1
                return false
            }
            if let lastReceipt = state.lastPresentedReceipt,
               lastReceipt.binding == receipt.binding,
               let lastPresented = lastReceipt.presentedAtNanoseconds,
               presentedAt < lastPresented {
                state.timingMetrics.rejectedPresentationReceiptCount &+= 1
                return false
            }
            state.lastPresentedReceipt = receipt
            state.lastAcceptedPresentationKey = uniqueKey
            state.timingMetrics.presentedFrameCount &+= 1
            state.timingMetrics.lastPresentedAtNanoseconds = presentedAt
            state.timingMetrics.lastPresentLatencyNanoseconds = receipt.presentationLatencyNanoseconds
            if let submittedAt = receipt.submittedAtNanoseconds {
                state.timingMetrics.lastSubmittedAtNanoseconds = submittedAt
                state.timingMetrics.lastSubmitLatencyNanoseconds = receipt.submitLatencyNanoseconds
            }
            return true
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
