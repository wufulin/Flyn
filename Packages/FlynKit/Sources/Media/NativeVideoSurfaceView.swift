import CoreGraphics
import CoreVideo
import DeviceCore
import Foundation
import Metal
import MetalKit
import os

/// 原生视频视图单次主线程画面提交记录（供绑定核验、旋转布局核验与重连代次隔离断言使用）。
public struct VideoRenderCommitRecord: Sendable, Equatable {
    public let sequence: UInt64
    public let deviceID: UUID
    public let session: SessionKey
    public let frameID: UInt64
    public let frameTag: String?
    public let geometryID: UInt64
    public let sourceSize: PixelSize
    public let displaySize: PixelSize
    public let orientation: VideoOrientation
    public let videoContentRect: CGRect
    public let bindingKey: SurfaceBindingKey
    public let committedAtNanoseconds: UInt64

    public init(
        sequence: UInt64,
        deviceID: UUID,
        session: SessionKey,
        frameID: UInt64,
        frameTag: String?,
        geometryID: UInt64,
        sourceSize: PixelSize,
        displaySize: PixelSize,
        orientation: VideoOrientation,
        videoContentRect: CGRect,
        bindingKey: SurfaceBindingKey,
        committedAtNanoseconds: UInt64
    ) {
        self.sequence = sequence
        self.deviceID = deviceID
        self.session = session
        self.frameID = frameID
        self.frameTag = frameTag
        self.geometryID = geometryID
        self.sourceSize = sourceSize
        self.displaySize = displaySize
        self.orientation = orientation
        self.videoContentRect = videoContentRect
        self.bindingKey = bindingKey
        self.committedAtNanoseconds = committedAtNanoseconds
    }

    public var displayedAspectRatio: Double {
        guard videoContentRect.height > 0 else { return 0 }
        return Double(videoContentRect.width / videoContentRect.height)
    }
}

/// 原生视频视图拒绝提交帧的原因。
public enum DroppedVideoSubmissionReason: Sendable, Equatable {
    case deviceMismatch(expected: UUID, actual: UUID)
    case staleSessionGeneration(minimumAccepted: UInt64, actual: UInt64)
    case unexpectedSession(expected: SessionKey, actual: SessionKey)
    case invalidGeometry(PixelSize)
    case surfaceTornDown
    case coordinatorRejected(reason: String)
}

/// 原生视频视图拒绝提交的帧审计记录。
public struct DroppedVideoSubmissionRecord: Sendable, Equatable {
    public let deviceID: UUID
    public let session: SessionKey
    public let frameID: UInt64
    public let frameTag: String?
    public let reason: DroppedVideoSubmissionReason
    public let observedAtNanoseconds: UInt64

    public init(
        deviceID: UUID,
        session: SessionKey,
        frameID: UInt64,
        frameTag: String?,
        reason: DroppedVideoSubmissionReason,
        observedAtNanoseconds: UInt64
    ) {
        self.deviceID = deviceID
        self.session = session
        self.frameID = frameID
        self.frameTag = frameTag
        self.reason = reason
        self.observedAtNanoseconds = observedAtNanoseconds
    }
}

/// 单台设备绑定的 macOS 原生 Metal 视频承载视图（`MTKView` / `NSView` 子类，运行于 `@MainActor`）。
///
/// 核心职责与安全不变量：
/// 1. 按设备与会话代次严格绑定（`boundDeviceID`、`expectedSession`、`minimumSessionGeneration`）；
/// 2. 帧从接收/解码到视图最终提交全程保留原 `(deviceID, SessionKey)`，在 `@MainActor` 最终提交前再次核对绑定与代次，
///    拦截断线重连前后已排队在主线程的旧代次回调，杜绝短暂错投或覆盖新画面；
/// 3. 每次有效提交及视口变化均按当前画面的有效展示尺寸（`displayContentPixelSize`）实时更新 `videoContentRect` 内容显示区域；
/// 4. 支持零实窗离屏 GPU 渲染读回（`renderOffscreenSnapshot`），无需打开任何桌面 `NSWindow` 即可精确核对画面像素与内容边界。
@MainActor
public final class NativeVideoSurfaceView: MTKView {
    public let surfaceID: UUID
    public let renderer: MetalVideoRenderer?

    public private(set) var boundWindowID: String
    public private(set) var boundDeviceID: UUID
    public private(set) var expectedSession: SessionKey?
    public private(set) var minimumSessionGeneration: UInt64
    public private(set) var bindingGeneration: UInt64 = 1
    public private(set) var currentBindingKey: SurfaceBindingKey
    public private(set) var viewportBoundsSize: CGSize
    public private(set) var isTornDown: Bool = false

    /// 最近一次通过最终绑定校验并提交到本视图的帧快照。
    public private(set) var committedFrameSnapshot: FrameSnapshot?
    /// 当前画面在视图坐标系（左上原点，单位 pt）中的实际视频内容显示区域（扣除黑边/留白）。
    public private(set) var videoContentRect: CGRect = .zero
    /// 按提交顺序记录的全部有效渲染提交记录。
    public private(set) var renderCommitRecords: [VideoRenderCommitRecord] = []
    /// 按拦截顺序记录的全部被拒旧帧/异机帧提交记录。
    public private(set) var droppedSubmissions: [DroppedVideoSubmissionRecord] = []

    public var zoomScale: Double = 1.0 {
        didSet {
            renderer?.setViewTransform(zoomScale: zoomScale, panOffset: .zero)
            recalculateVideoContentRect()
            if committedFrameSnapshot != nil {
                needsDisplay = true
            }
        }
    }

    /// 内部已校验帧槽：仅接收通过 `@MainActor` 最终绑定与代次校验的帧，防止后台未校验帧直接上屏。
    private let verifiedFrameSlot: LatestFrameSlot
    private let clock: any MonotonicClock
    private var nextCommitSequence: UInt64 = 1
    private var pendingNeedsDisplayFlag: Bool = false

    override public var needsDisplay: Bool {
        get { super.needsDisplay || pendingNeedsDisplayFlag }
        set {
            pendingNeedsDisplayFlag = newValue
            super.needsDisplay = newValue
        }
    }

    override public func setNeedsDisplay(_ invalidRect: CGRect) {
        if !invalidRect.isEmpty {
            pendingNeedsDisplayFlag = true
        }
        super.setNeedsDisplay(invalidRect)
    }

    public init(
        windowID: String = "window.android.usb",
        deviceID: UUID,
        initialExpectedSession: SessionKey? = nil,
        viewportSize: CGSize = CGSize(width: 360, height: 640),
        metalDevice: MTLDevice? = MTLCreateSystemDefaultDevice(),
        clock: any MonotonicClock = SystemMonotonicClock(),
        onPresented: (@Sendable (PresentationReceipt) -> Void)? = nil
    ) {
        let sid = UUID()
        let initialKey = SurfaceBindingKey(
            windowID: windowID,
            surfaceID: sid,
            bindingGeneration: 1,
            deviceID: deviceID
        )
        let slot = LatestFrameSlot(deviceID: deviceID)
        if let initialExpectedSession, initialExpectedSession.deviceID == deviceID {
            slot.advanceWatermark(
                sessionGeneration: initialExpectedSession.generation,
                formatGeneration: 0,
                clearExistingFrame: true
            )
        }

        self.surfaceID = sid
        self.boundWindowID = windowID
        self.boundDeviceID = deviceID
        self.expectedSession = (initialExpectedSession?.deviceID == deviceID) ? initialExpectedSession : nil
        self.minimumSessionGeneration = initialExpectedSession?.generation ?? 1
        self.currentBindingKey = initialKey
        self.viewportBoundsSize = viewportSize
        self.verifiedFrameSlot = slot
        self.clock = clock

        if let metalDevice,
           let createdRenderer = try? MetalVideoRenderer(
               device: metalDevice,
               frameSlot: slot,
               bindingKey: initialKey,
               clock: clock,
               onPresented: onPresented
           ) {
            self.renderer = createdRenderer
        } else {
            self.renderer = nil
        }

        super.init(frame: CGRect(origin: .zero, size: viewportSize), device: metalDevice)
        self.colorPixelFormat = .bgra8Unorm
        self.clearColor = MTLClearColor(red: 0.06, green: 0.09, blue: 0.14, alpha: 1.0)
        self.framebufferOnly = false
        self.preferredFramesPerSecond = 30
        self.enableSetNeedsDisplay = true
        self.isPaused = true
        self.autoResizeDrawable = true
        self.drawableSize = viewportSize
        self.delegate = self.renderer
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 当前视图的视频内容显示区域宽高比（无有效画面时为 `nil`）。
    public var displayedContentAspectRatio: Double? {
        guard videoContentRect.width > 0, videoContentRect.height > 0 else {
            return nil
        }
        return Double(videoContentRect.width / videoContentRect.height)
    }

    /// 更新视图逻辑视口尺寸，并立即按当前帧有效尺寸重算视频内容显示区域。
    public func setViewportSize(_ newSize: CGSize) {
        let clamped = CGSize(width: max(1, newSize.width), height: max(1, newSize.height))
        self.viewportBoundsSize = clamped
        self.frame = CGRect(origin: .zero, size: clamped)
        self.drawableSize = clamped
        recalculateVideoContentRect()
        self.needsDisplay = true
    }

    /// 绑定或切换至新的会话代次（例如首次启动已授权会话，或断线重连进入新代次）。
    public func bindToSession(
        _ session: SessionKey,
        windowID: String? = nil,
        clearDisplayedFrame: Bool = true,
        onPresented: (@Sendable (PresentationReceipt) -> Void)? = nil
    ) {
        guard session.deviceID == boundDeviceID else { return }
        isTornDown = false
        if let windowID {
            self.boundWindowID = windowID
        }
        self.minimumSessionGeneration = max(self.minimumSessionGeneration, session.generation)
        self.expectedSession = session
        self.bindingGeneration &+= 1

        let newKey = SurfaceBindingKey(
            windowID: self.boundWindowID,
            surfaceID: self.surfaceID,
            bindingGeneration: self.bindingGeneration,
            deviceID: self.boundDeviceID
        )
        self.currentBindingKey = newKey

        let hadCommittedFrame = (committedFrameSnapshot != nil)
        verifiedFrameSlot.setFrozenForDisconnect(false)
        verifiedFrameSlot.advanceWatermark(
            sessionGeneration: session.generation,
            formatGeneration: 0,
            clearExistingFrame: clearDisplayedFrame
        )
        renderer?.rebind(
            frameSlot: verifiedFrameSlot,
            bindingKey: newKey,
            onPresented: onPresented
        )
        self.enableSetNeedsDisplay = true
        self.isPaused = true
        self.delegate = self.renderer
        if clearDisplayedFrame {
            committedFrameSnapshot = nil
            videoContentRect = .zero
            if hadCommittedFrame {
                needsDisplay = true
            }
        }
    }

    /// 使指定及更早代次立即失效（用于断线或退出投屏时第一时间拦截已排队的旧代次回调）。
    public func invalidateSessionGeneration(
        upToAndIncluding staleGeneration: UInt64,
        freezeLastFrame: Bool = true,
        clearDisplayedFrame: Bool = false
    ) {
        let hadCommittedFrame = (committedFrameSnapshot != nil)
        let nextMin = staleGeneration &+ 1
        if nextMin > minimumSessionGeneration {
            minimumSessionGeneration = nextMin
        }
        if let expected = expectedSession, expected.generation <= staleGeneration {
            expectedSession = nil
        }
        verifiedFrameSlot.setFrozenForDisconnect(freezeLastFrame && !clearDisplayedFrame)
        verifiedFrameSlot.advanceWatermark(
            sessionGeneration: minimumSessionGeneration,
            formatGeneration: 0,
            clearExistingFrame: clearDisplayedFrame
        )
        if clearDisplayedFrame {
            committedFrameSnapshot = nil
            videoContentRect = .zero
            if hadCommittedFrame {
                needsDisplay = true
            }
        }
    }

    /// 卸载并停止接收后续帧提交。
    /// 当 `clearDisplayedFrame == true` 时调用 `clearForWindowCloseOrReopen()` 清空旧画面并推进同代次最小帧号门槛，
    /// 避免将 `activeFormatGeneration` 锁死为 `UInt64.max` 导致不断线关窗重开（同会话代次重绑）永久丢帧。
    public func teardownSurface(clearDisplayedFrame: Bool = false) {
        isTornDown = true
        isPaused = true
        delegate = nil
        expectedSession = nil
        if clearDisplayedFrame {
            verifiedFrameSlot.clearForWindowCloseOrReopen()
            committedFrameSnapshot = nil
            videoContentRect = .zero
        }
    }

    /// 仅记录协调器前置门禁（如设备未授权、已拔线或非活跃会话）拒绝的帧，绝不发布至帧槽、不改布局、不触发重绘。
    public func recordRejectedSubmission(
        _ frame: PresentedFrame,
        originDeviceID: UUID,
        originSession: SessionKey,
        frameTag: String?,
        reason: DroppedVideoSubmissionReason
    ) {
        droppedSubmissions.append(
            DroppedVideoSubmissionRecord(
                deviceID: originDeviceID,
                session: originSession,
                frameID: frame.snapshot.frameID,
                frameTag: frameTag,
                reason: reason,
                observedAtNanoseconds: clock.nowNanoseconds()
            )
        )
    }

    /// 在主线程执行最终设备绑定与会话代次核对，通过后提交画面并更新布局内容区域。
    ///
    /// - Parameters:
    ///   - frame: 解码或回放产出的视频帧（保留原始 `snapshot.session`）。
    ///   - originDeviceID: 传输接收端记录的源设备 ID（须与帧快照及本视图绑定设备三方一致）。
    ///   - originSession: 传输接收端记录的源会话代次（须与帧快照及本视图当前期望会话一致）。
    ///   - frameTag: 可选脱敏帧标记，用于离线复验追踪。
    /// - Returns: 是否通过最终核对并成功提交到本视图。
    @discardableResult
    public func submitFrameOnMainThread(
        _ frame: PresentedFrame,
        originDeviceID: UUID? = nil,
        originSession: SessionKey? = nil,
        frameTag: String? = nil
    ) -> Bool {
        let now = clock.nowNanoseconds()
        let actualDeviceID = originDeviceID ?? frame.snapshot.session.deviceID
        let actualSession = originSession ?? frame.snapshot.session

        guard !isTornDown else {
            droppedSubmissions.append(
                DroppedVideoSubmissionRecord(
                    deviceID: actualDeviceID,
                    session: actualSession,
                    frameID: frame.snapshot.frameID,
                    frameTag: frameTag,
                    reason: .surfaceTornDown,
                    observedAtNanoseconds: now
                )
            )
            return false
        }

        // 1. 最终提交前核对设备身份（接收端记录、帧自身快照与本视图绑定设备必须完全一致）。
        guard actualDeviceID == boundDeviceID,
              frame.snapshot.session.deviceID == boundDeviceID,
              actualSession.deviceID == boundDeviceID else {
            droppedSubmissions.append(
                DroppedVideoSubmissionRecord(
                    deviceID: actualDeviceID,
                    session: actualSession,
                    frameID: frame.snapshot.frameID,
                    frameTag: frameTag,
                    reason: .deviceMismatch(expected: boundDeviceID, actual: actualDeviceID),
                    observedAtNanoseconds: now
                )
            )
            return false
        }

        // 2. 最终提交前核对单调代次水位线与传输源代次一致性。
        guard actualSession == frame.snapshot.session,
              actualSession.generation >= minimumSessionGeneration else {
            droppedSubmissions.append(
                DroppedVideoSubmissionRecord(
                    deviceID: actualDeviceID,
                    session: actualSession,
                    frameID: frame.snapshot.frameID,
                    frameTag: frameTag,
                    reason: .staleSessionGeneration(
                        minimumAccepted: minimumSessionGeneration,
                        actual: min(actualSession.generation, frame.snapshot.session.generation)
                    ),
                    observedAtNanoseconds: now
                )
            )
            return false
        }

        // 3. 若当前必须严格匹配指定活跃会话（如断线后、或重连新代次等待首帧期间），拦截所有非当前活跃会话的迟到回调。
        guard let expected = expectedSession else {
            droppedSubmissions.append(
                DroppedVideoSubmissionRecord(
                    deviceID: actualDeviceID,
                    session: actualSession,
                    frameID: frame.snapshot.frameID,
                    frameTag: frameTag,
                    reason: .staleSessionGeneration(
                        minimumAccepted: minimumSessionGeneration,
                        actual: actualSession.generation
                    ),
                    observedAtNanoseconds: now
                )
            )
            return false
        }

        guard actualSession == expected else {
            droppedSubmissions.append(
                DroppedVideoSubmissionRecord(
                    deviceID: actualDeviceID,
                    session: actualSession,
                    frameID: frame.snapshot.frameID,
                    frameTag: frameTag,
                    reason: .unexpectedSession(expected: expected, actual: actualSession),
                    observedAtNanoseconds: now
                )
            )
            return false
        }

        // 4. 校验几何有效性并按当前帧有效展示尺寸计算视频内容显示区域。
        let viewport = currentSurfaceViewport()
        guard frame.snapshot.isGeometryValidForInput,
              let contentRect = CoordinateMapper.transformedContentRect(in: viewport, frame: frame.snapshot),
              contentRect.width > 0,
              contentRect.height > 0 else {
            droppedSubmissions.append(
                DroppedVideoSubmissionRecord(
                    deviceID: actualDeviceID,
                    session: actualSession,
                    frameID: frame.snapshot.frameID,
                    frameTag: frameTag,
                    reason: .invalidGeometry(frame.snapshot.sourceSize),
                    observedAtNanoseconds: now
                )
            )
            return false
        }

        guard verifiedFrameSlot.publish(frame) else {
            droppedSubmissions.append(
                DroppedVideoSubmissionRecord(
                    deviceID: actualDeviceID,
                    session: actualSession,
                    frameID: frame.snapshot.frameID,
                    frameTag: frameTag,
                    reason: .staleSessionGeneration(
                        minimumAccepted: minimumSessionGeneration,
                        actual: actualSession.generation
                    ),
                    observedAtNanoseconds: now
                )
            )
            return false
        }

        committedFrameSnapshot = frame.snapshot
        videoContentRect = contentRect

        let seq = nextCommitSequence
        nextCommitSequence &+= 1
        renderCommitRecords.append(
            VideoRenderCommitRecord(
                sequence: seq,
                deviceID: boundDeviceID,
                session: actualSession,
                frameID: frame.snapshot.frameID,
                frameTag: frameTag,
                geometryID: frame.snapshot.geometryID,
                sourceSize: frame.snapshot.sourceSize,
                displaySize: frame.snapshot.displayContentPixelSize,
                orientation: frame.snapshot.orientation,
                videoContentRect: contentRect,
                bindingKey: currentBindingKey,
                committedAtNanoseconds: now
            )
        )
        self.needsDisplay = true
        return true
    }

    /// 离屏执行本视图绑定的真实 Metal 着色器渲染并读回像素与内容边界（全程不打开任何桌面窗口）。
    public func renderOffscreenSnapshot(scaleFactor: CGFloat = 1.0) throws -> OffscreenPixelFrame {
        guard let renderer else {
            throw MetalRendererError.metalDeviceUnavailable
        }
        return try renderer.renderOffscreen(
            viewport: currentSurfaceViewport(),
            scaleFactor: scaleFactor
        )
    }

    public func currentSurfaceViewport() -> SurfaceViewport {
        let currentSize = bounds.size.width > 0 && bounds.size.height > 0
            ? bounds.size
            : viewportBoundsSize
        return SurfaceViewport(
            boundsSize: currentSize,
            zoomScale: zoomScale,
            panOffset: .zero,
            isTopLeftOrigin: true
        )
    }

    private func recalculateVideoContentRect() {
        guard let snapshot = committedFrameSnapshot else {
            videoContentRect = .zero
            return
        }
        videoContentRect = CoordinateMapper.transformedContentRect(
            in: currentSurfaceViewport(),
            frame: snapshot
        ) ?? .zero
    }
}
