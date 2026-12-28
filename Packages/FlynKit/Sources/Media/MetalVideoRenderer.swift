import CoreGraphics
import CoreVideo
import DeviceCore
import Foundation
import Metal
import MetalKit
import QuartzCore
import os

/// Metal Uniform 布局，与 VideoShaders.metal 的 VideoUniforms 字节对齐保持一致。
public struct MetalVideoUniforms: Sendable {
    public var viewportRect: SIMD4<Float>
    public var activeCrop: SIMD4<Float>
    public var rotationSteps: Int32
    public var colorSpaceMode: Int32
    public var cornerRadiusNorm: Float
    public var aspectRatio: Float

    public init(
        viewportRect: SIMD4<Float>,
        activeCrop: SIMD4<Float>,
        rotationSteps: Int32,
        colorSpaceMode: Int32,
        cornerRadiusNorm: Float = 0,
        aspectRatio: Float = 1
    ) {
        self.viewportRect = viewportRect
        self.activeCrop = activeCrop
        self.rotationSteps = rotationSteps
        self.colorSpaceMode = colorSpaceMode
        self.cornerRadiusNorm = cornerRadiusNorm
        self.aspectRatio = aspectRatio
    }
}

public enum MetalRendererError: Error, Sendable {
    case metalDeviceUnavailable
    case commandQueueUnavailable
    case shaderCompilationFailed(String)
    case textureCacheCreationFailed(CVReturn)
    case invalidOffscreenDimensions(CGSize)
    case offscreenTextureCreationFailed
    case commandBufferExecutionFailed
}

/// 离屏渲染像素采样颜色（RGBA 8-bit）。
public struct OffscreenRGBAColor: Sendable, Equatable {
    public let r: UInt8
    public let g: UInt8
    public let b: UInt8
    public let a: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }
}

/// Metal 渲染器离屏快照结果（无需创建或展示 NSWindow，供原生视图离屏像素与宽高比核验使用）。
public struct OffscreenPixelFrame: Sendable {
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let bytesPerRow: Int
    public let bgraBytes: [UInt8]
    public let viewportSize: CGSize
    public let scaleFactor: CGFloat
    public let contentRectInPoints: CGRect?
    public let contentRectInPixels: CGRect?
    public let snapshot: FrameSnapshot?

    public init(
        pixelWidth: Int,
        pixelHeight: Int,
        bytesPerRow: Int,
        bgraBytes: [UInt8],
        viewportSize: CGSize,
        scaleFactor: CGFloat,
        contentRectInPoints: CGRect?,
        contentRectInPixels: CGRect?,
        snapshot: FrameSnapshot?
    ) {
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.bytesPerRow = bytesPerRow
        self.bgraBytes = bgraBytes
        self.viewportSize = viewportSize
        self.scaleFactor = scaleFactor
        self.contentRectInPoints = contentRectInPoints
        self.contentRectInPixels = contentRectInPixels
        self.snapshot = snapshot
    }

    /// 读取指定整数像素位置（左上原点）的 RGBA 颜色。
    public func colorAtPixel(x: Int, y: Int) -> OffscreenRGBAColor? {
        guard x >= 0, x < pixelWidth, y >= 0, y < pixelHeight else {
            return nil
        }
        let offset = y * bytesPerRow + x * 4
        guard offset + 3 < bgraBytes.count else {
            return nil
        }
        let b = bgraBytes[offset]
        let g = bgraBytes[offset + 1]
        let r = bgraBytes[offset + 2]
        let a = bgraBytes[offset + 3]
        return OffscreenRGBAColor(r: r, g: g, b: b, a: a)
    }

    /// 读取逻辑视口坐标点（左上原点，单位 pt）处的渲染颜色。
    public func colorAtViewPoint(_ point: CGPoint) -> OffscreenRGBAColor? {
        let px = Int((point.x * scaleFactor).rounded(.down))
        let py = Int((point.y * scaleFactor).rounded(.down))
        return colorAtPixel(x: px, y: py)
    }

    /// 在有效视频内容矩形（`contentRectInPixels`）内部按归一化坐标 `(u, v) ∈ [0, 1]` 采样渲染颜色。
    public func colorInContent(normalizedU: Double, normalizedV: Double) -> OffscreenRGBAColor? {
        guard let rect = contentRectInPixels, rect.width > 0, rect.height > 0 else {
            return nil
        }
        let clampedU = min(max(normalizedU, 0.0), 0.999_999)
        let clampedV = min(max(normalizedV, 0.0), 0.999_999)
        let px = min(max(Int(floor(Double(rect.minX) + clampedU * Double(rect.width))), 0), pixelWidth - 1)
        let py = min(max(Int(floor(Double(rect.minY) + clampedV * Double(rect.height))), 0), pixelHeight - 1)
        return colorAtPixel(x: px, y: py)
    }

    /// 构造内存 `CGImage`（不落盘）。
    public func makeCGImage() -> CGImage? {
        guard pixelWidth > 0, pixelHeight > 0, !bgraBytes.isEmpty else {
            return nil
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let data = Data(bgraBytes) as CFData
        guard let provider = CGDataProvider(data: data) else {
            return nil
        }
        return CGImage(
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

/// 生产 Metal 渲染管线在无窗口内存纹理上的单次绘制结果（供无头离线回归核对实际画面矩形、像素与画面来源，0 NSWindow）。
public struct OffscreenRenderedFrame: @unchecked Sendable {
    public let texture: MTLTexture
    public let viewportSize: CGSize
    public let boundDeviceID: UUID?
    public let drawnSnapshot: FrameSnapshot?
    public let contentRect: CGRect?

    /// 读取指定像素坐标处的 BGRA 通道值（左上原点，范围 0..<width × 0..<height）。
    public func readBGRA(x: Int, y: Int) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8)? {
        guard x >= 0, y >= 0, x < texture.width, y < texture.height else {
            return nil
        }
        var pixel: [UInt8] = [0, 0, 0, 0]
        texture.getBytes(
            &pixel,
            bytesPerRow: 4,
            from: MTLRegionMake2D(x, y, 1, 1),
            mipmapLevel: 0
        )
        return (b: pixel[0], g: pixel[1], r: pixel[2], a: pixel[3])
    }
}

private final class RetainedGPUResources: @unchecked Sendable {
    let objects: [AnyObject]
    init(_ objects: [AnyObject]) { self.objects = objects }
}

/// 可呈现目标帧缓冲抽象（生产 `CAMetalDrawable` 与离线可控上屏探针共用同一套 `draw` 提交、代次栅栏与 `addPresentedHandler` 路径）。
public protocol MetalPresentableDrawable: AnyObject {
    func addPresentedHandler(_ handler: @escaping @Sendable (CFTimeInterval) -> Void)
    func encodePresent(on commandBuffer: MTLCommandBuffer)
}

private final class CAMetalPresentableDrawableAdapter: MetalPresentableDrawable {
    let drawable: any CAMetalDrawable

    init(_ drawable: any CAMetalDrawable) {
        self.drawable = drawable
    }

    func addPresentedHandler(_ handler: @escaping @Sendable (CFTimeInterval) -> Void) {
        drawable.addPresentedHandler { presented in
            handler(presented.presentedTime)
        }
    }

    func encodePresent(on commandBuffer: MTLCommandBuffer) {
        commandBuffer.present(drawable)
    }
}

/// 基于 CVMetalTextureCache 的低延迟 Metal 视频渲染器（支持 NV12 双平面与 BGRA 单平面）。
///
/// 关键保证：
/// - 视口矩形严格复用 `CoordinateMapper.transformedContentRect`，保证画面绘制与输入坐标换算完全一致；
/// - 支持运行时安全重绑 `frameSlot` 与 `SurfaceBindingKey`，确保画布、目标设备与实际呈现帧一一对应；
/// - 仅在真实上屏回调（`MTLDrawable.addPresentedHandler`）中写入 `PresentationReceipt` 与 `presentedAtNanoseconds`；
/// - 将 CVMetalTexture 与 CVPixelBuffer 持有到 GPU 命令缓冲执行完毕，避免渲染中途帧被释放。
public final class MetalVideoRenderer: NSObject, MTKViewDelegate, @unchecked Sendable {
    public let device: MTLDevice

    private let commandQueue: MTLCommandQueue
    private let bgraPipelineState: MTLRenderPipelineState
    private let nv12PipelineState: MTLRenderPipelineState
    private let textureCache: CVMetalTextureCache
    private let clock: any MonotonicClock

    private struct UniqueFrameKey: Equatable {
        var sessionGeneration: UInt64
        var binding: SurfaceBindingKey
        var frameID: UInt64
    }

    private enum SubmittedPassKind: Equatable {
        case clear(effectiveMinGeneration: UInt64)
        case frame(FrameSnapshot)
    }

    private struct SubmittedPass: Equatable {
        let sequence: UInt64
        let bindingKey: SurfaceBindingKey?
        let kind: SubmittedPassKind
    }

    private enum UnderlyingPresentedContent: Equatable {
        case empty
        case clear(effectiveMinGeneration: UInt64, sequence: UInt64)
        case frame(FrameSnapshot, sequence: UInt64)
    }

    private struct DisplayIsolationHostBox: @unchecked Sendable {
        weak var hostView: MTKView?
        weak var hostLayer: CALayer?
        var shieldLayer: CALayer?
        var appliedRevision: UInt64 = 0
    }

    private struct RendererState {
        var frameSlot: LatestFrameSlot
        var bindingKey: SurfaceBindingKey?
        var onPresented: (@Sendable (PresentationReceipt) -> Void)?
        var zoomScale: Double = 1.0
        var panOffset: CGPoint = .zero
        var minimumSessionGeneration: UInt64 = 0
        var displayedSnapshot: FrameSnapshot?
        var lastPresentedFrameID: UInt64 = 0
        var lastSubmittedUniqueKey: UniqueFrameKey?
        var renderedDrawCount: UInt64 = 0
        var submissionSequence: UInt64 = 0
        var invalidationFenceSeq: UInt64 = 0
        var latestConfirmedPresentedSeq: UInt64 = 0
        var latestObservedDrawableSeq: UInt64 = 0
        var inFlightPasses: [SubmittedPass] = []
        var underlyingPresentedContent: UnderlyingPresentedContent = .empty
        var isDisplayOccluded: Bool = false
        var occlusionRevision: UInt64 = 0
    }

    private let stateLock: OSAllocatedUnfairLock<RendererState>
    private let displayHostLock = OSAllocatedUnfairLock(initialState: DisplayIsolationHostBox())
    private let renderCommitLock = OSAllocatedUnfairLock<Void>(initialState: ())

    public init(
        device: MTLDevice? = MTLCreateSystemDefaultDevice(),
        frameSlot: LatestFrameSlot,
        bindingKey: SurfaceBindingKey? = nil,
        clock: any MonotonicClock = SystemMonotonicClock(),
        colorPixelFormat: MTLPixelFormat = .bgra8Unorm,
        onPresented: (@Sendable (PresentationReceipt) -> Void)? = nil
    ) throws {
        guard let device else {
            throw MetalRendererError.metalDeviceUnavailable
        }
        guard let commandQueue = device.makeCommandQueue() else {
            throw MetalRendererError.commandQueueUnavailable
        }

        let library = try Self.loadShaderLibrary(device: device)

        guard let vertexFn = library.makeFunction(name: "flynVideoVertex"),
              let bgraFn = library.makeFunction(name: "flynBGRAFragment"),
              let nv12Fn = library.makeFunction(name: "flynNV12Fragment") else {
            throw MetalRendererError.shaderCompilationFailed("缺少必需的 Metal 着色器入口")
        }

        let bgraDesc = MTLRenderPipelineDescriptor()
        bgraDesc.vertexFunction = vertexFn
        bgraDesc.fragmentFunction = bgraFn
        bgraDesc.colorAttachments[0].pixelFormat = colorPixelFormat
        let bgraPipeline = try device.makeRenderPipelineState(descriptor: bgraDesc)

        let nv12Desc = MTLRenderPipelineDescriptor()
        nv12Desc.vertexFunction = vertexFn
        nv12Desc.fragmentFunction = nv12Fn
        nv12Desc.colorAttachments[0].pixelFormat = colorPixelFormat
        let nv12Pipeline = try device.makeRenderPipelineState(descriptor: nv12Desc)

        var cache: CVMetalTextureCache?
        let cacheStatus = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        guard cacheStatus == kCVReturnSuccess, let textureCache = cache else {
            throw MetalRendererError.textureCacheCreationFailed(cacheStatus)
        }

        self.device = device
        self.commandQueue = commandQueue
        self.bgraPipelineState = bgraPipeline
        self.nv12PipelineState = nv12Pipeline
        self.textureCache = textureCache
        self.clock = clock
        self.stateLock = OSAllocatedUnfairLock(
            initialState: RendererState(
                frameSlot: frameSlot,
                bindingKey: bindingKey,
                onPresented: onPresented
            )
        )
        super.init()
    }

    public var frameSlot: LatestFrameSlot {
        stateLock.withLock { $0.frameSlot }
    }

    public var currentBindingKey: SurfaceBindingKey? {
        stateLock.withLock { $0.bindingKey }
    }

    /// 原子重绑渲染器到新的帧槽与画布绑定键（修复 SwiftUI 复用 NSView 时帧槽不切换的错绑风险）。
    public func rebind(
        frameSlot: LatestFrameSlot,
        bindingKey: SurfaceBindingKey,
        onPresented: (@Sendable (PresentationReceipt) -> Void)?
    ) {
        let didChangeOcclusion = renderCommitLock.withLockUnchecked {
            stateLock.withLock { state -> Bool in
                let hasExistingOrInFlightFrame: Bool = {
                    if case .frame = state.underlyingPresentedContent { return true }
                    return state.inFlightPasses.contains {
                        if case .frame = $0.kind { return true }
                        return false
                    }
                }()
                state.frameSlot = frameSlot
                state.bindingKey = bindingKey
                state.onPresented = onPresented
                state.minimumSessionGeneration = 0
                state.displayedSnapshot = nil
                state.lastPresentedFrameID = 0
                state.lastSubmittedUniqueKey = nil
                state.invalidationFenceSeq = state.submissionSequence
                if hasExistingOrInFlightFrame && !state.isDisplayOccluded {
                    state.isDisplayOccluded = true
                    state.occlusionRevision &+= 1
                    return true
                }
                return false
            }
        }
        if didChangeOcclusion {
            syncDisplayIsolationOnMainThread()
        }
    }

    /// 绑定承载 `MetalVideoRenderer` 的 `MTKView`，用于在会话代次失效时于主线程同步挂载不透明清屏遮挡层。
    public func attachDisplayView(_ view: MTKView?) {
        displayHostLock.withLockUnchecked { box in
            if box.hostView !== view {
                box.shieldLayer?.removeFromSuperlayer()
                box.shieldLayer = nil
                box.hostView = view
                box.hostLayer = nil
                box.appliedRevision = 0
            }
        }
        syncDisplayIsolationOnMainThread()
    }

    /// 解除已绑定的 `MTKView` 显示层引用。
    public func detachDisplayView(_ view: MTKView? = nil) {
        let shouldCleanupOnMain = Thread.isMainThread
        displayHostLock.withLockUnchecked { box in
            guard view == nil || box.hostView === view else { return }
            let oldShield = box.shieldLayer
            box.shieldLayer = nil
            box.hostView = nil
            box.hostLayer = nil
            box.appliedRevision = 0
            if shouldCleanupOnMain {
                oldShield?.removeFromSuperlayer()
            } else if let oldShield {
                let retained = RetainedGPUResources([oldShield])
                DispatchQueue.main.async {
                    for case let layer as CALayer in retained.objects {
                        layer.removeFromSuperlayer()
                    }
                }
            }
        }
    }

    /// 绑定原始 `CALayer` 显示层（供无视图宿主层同步遮挡隔离）。
    public func attachDisplayLayer(_ layer: CALayer?) {
        displayHostLock.withLockUnchecked { box in
            if box.hostLayer !== layer {
                box.shieldLayer?.removeFromSuperlayer()
                box.shieldLayer = nil
                box.hostView = nil
                box.hostLayer = layer
                box.appliedRevision = 0
            }
        }
        syncDisplayIsolationOnMainThread()
    }

    /// 当前显示层是否处于代次失效遮挡隔离态（在途旧代次帧即便晚于失效上屏也保持被遮挡，直至清屏或有效新代次帧确认上屏后才解除）。
    public var isDisplayOccluded: Bool {
        stateLock.withLock { $0.isDisplayOccluded }
    }

    /// 在主线程立即同步不透明清屏遮挡层状态（禁用 CoreAnimation 隐式过渡动画，按单调版本号防旧回调回退）。
    public func syncDisplayIsolationOnMainThread() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.syncDisplayIsolationOnMainThread()
            }
            return
        }
        MainActor.assumeIsolated {
            let target = stateLock.withLock { state in
                (shouldOcclude: state.isDisplayOccluded, revision: state.occlusionRevision)
            }
            displayHostLock.withLockUnchecked { box in
                let resolvedLayer: CALayer?
                if let hostLayer = box.hostLayer {
                    resolvedLayer = hostLayer
                } else if let hostView = box.hostView {
                    hostView.wantsLayer = true
                    resolvedLayer = hostView.layer
                } else {
                    resolvedLayer = nil
                }

                guard let parentLayer = resolvedLayer else {
                    box.appliedRevision = max(box.appliedRevision, target.revision)
                    return
                }

                let shield: CALayer
                if let existing = box.shieldLayer, existing.superlayer === parentLayer {
                    shield = existing
                } else {
                    box.shieldLayer?.removeFromSuperlayer()
                    let created = CALayer()
                    created.name = "com.flyn.metal.occlusionShield"
                    created.isOpaque = true
                    created.backgroundColor = CGColor(srgbRed: 0.06, green: 0.09, blue: 0.14, alpha: 1.0)
                    created.zPosition = 10_000
                    created.actions = [
                        "hidden": NSNull(),
                        "opacity": NSNull(),
                        "bounds": NSNull(),
                        "position": NSNull(),
                        "contents": NSNull(),
                        "backgroundColor": NSNull(),
                        "sublayers": NSNull(),
                        "onOrderIn": NSNull(),
                        "onOrderOut": NSNull()
                    ]
                    created.frame = parentLayer.bounds
                    created.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    created.isHidden = !target.shouldOcclude
                    parentLayer.addSublayer(created)
                    CATransaction.commit()
                    box.shieldLayer = created
                    box.appliedRevision = max(box.appliedRevision, target.revision)
                    return
                }

                guard target.revision >= box.appliedRevision || shield.isHidden == target.shouldOcclude else {
                    return
                }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                shield.frame = parentLayer.bounds
                shield.isHidden = !target.shouldOcclude
                CATransaction.commit()
                box.appliedRevision = max(box.appliedRevision, target.revision)
            }
        }
    }

    /// 当前在原生 Metal 渲染端最后一次有效提交显示的帧快照（清屏或尚未显示首帧时为 nil）。
    public var displayedSnapshot: FrameSnapshot? {
        stateLock.withLock { $0.displayedSnapshot }
    }

    /// 按代次作用域使原生显示端失效并同步隔离旧代次显示层（与最终显示提交严格按序串行）：
    /// 1. 推进显示端最低有效代次水位线至 `invalidatedGeneration + 1`；
    /// 2. 仅当底层已上屏画面或在途已提交渲染属于 `<= invalidatedGeneration` 时清除 `displayedSnapshot` 并设立提交栅栏、开启遮挡层，
    ///    确保已调用 `present`/`commit` 但尚未上屏的在途旧帧在失效返回后即使完成上屏也无法露出画面，同时绝不误遮已确认上屏的更新代次画面。
    public func invalidateDisplay(throughGeneration invalidatedGeneration: UInt64) {
        let shouldSyncOcclusion = renderCommitLock.withLockUnchecked {
            stateLock.withLock { state -> Bool in
                let nextMin = invalidatedGeneration &+ 1
                if nextMin > state.minimumSessionGeneration {
                    state.minimumSessionGeneration = nextMin
                }
                if let displayed = state.displayedSnapshot,
                   displayed.session.generation <= invalidatedGeneration {
                    state.displayedSnapshot = nil
                    state.lastPresentedFrameID = 0
                    state.lastSubmittedUniqueKey = nil
                }

                let underlyingHasInvalidatedFrame: Bool = {
                    if case .frame(let snap, _) = state.underlyingPresentedContent {
                        return snap.session.generation <= invalidatedGeneration
                    }
                    return false
                }()

                let maxInvalidInFlightSeq = state.inFlightPasses.compactMap { pass -> UInt64? in
                    if case .frame(let snap) = pass.kind,
                       snap.session.generation <= invalidatedGeneration {
                        return pass.sequence
                    }
                    return nil
                }.max()

                if let maxInvalidInFlightSeq, maxInvalidInFlightSeq > state.invalidationFenceSeq {
                    state.invalidationFenceSeq = maxInvalidInFlightSeq
                }

                if underlyingHasInvalidatedFrame || maxInvalidInFlightSeq != nil {
                    if underlyingHasInvalidatedFrame,
                       case .frame(_, let presentedSeq) = state.underlyingPresentedContent,
                       presentedSeq > state.invalidationFenceSeq {
                        state.invalidationFenceSeq = presentedSeq
                    }
                    state.isDisplayOccluded = true
                    state.occlusionRevision &+= 1
                    return true
                }
                return false
            }
        }
        if shouldSyncOcclusion {
            syncDisplayIsolationOnMainThread()
        }
    }

    /// 将 `MTLDrawable.presentedTime`（Mach 单调时钟秒值，与 `CACurrentMediaTime()` / `DispatchTime.now().uptimeNanoseconds` 同源）
    /// 换算为纳秒。若 `presentedTime <= 0` 或不可用，严格返回 `nil`，绝不用回调到达时间伪造上屏时间。
    public static func convertDrawablePresentedTimeToNanoseconds(_ presentedTime: CFTimeInterval) -> UInt64? {
        guard presentedTime.isFinite, presentedTime > 0 else {
            return nil
        }
        let scaled = (presentedTime * 1_000_000_000.0).rounded()
        guard scaled.isFinite, scaled > 0, scaled < Double(UInt64.max) else {
            return nil
        }
        return UInt64(scaled)
    }

    /// 构造三时间戳分离的 `PresentationReceipt`：
    /// - `producedAtNanoseconds`: 帧生产时间
    /// - `submittedAtNanoseconds`: `commandBuffer.present(drawable)` 提交前时间
    /// - `presentedAtNanoseconds`: 严格源自 `MTLDrawable.presentedTime`；不可用时为 `nil`
    /// - `callbackObservedAtNanoseconds`: 仅作诊断字段记录回调到达时间，不冒充显示时间
    public static func makePresentationReceipt(
        binding: SurfaceBindingKey,
        snapshot: FrameSnapshot,
        submittedAtNanoseconds: UInt64,
        drawablePresentedTime: CFTimeInterval,
        callbackObservedAtNanoseconds: UInt64
    ) -> PresentationReceipt {
        PresentationReceipt(
            binding: binding,
            session: snapshot.session,
            frameID: snapshot.frameID,
            geometryID: snapshot.geometryID,
            producedAtNanoseconds: snapshot.producedAtNanoseconds,
            submittedAtNanoseconds: max(submittedAtNanoseconds, snapshot.producedAtNanoseconds),
            presentedAtNanoseconds: convertDrawablePresentedTimeToNanoseconds(drawablePresentedTime),
            callbackObservedAtNanoseconds: callbackObservedAtNanoseconds
        )
    }

    /// 判断本次绘制的 `(session.generation, binding, frameID)` 是否应提交新的呈现回执（唯一帧去重 + 冻结期零上报）。
    public func claimUniqueSubmissionIfNeeded(
        snapshot: FrameSnapshot,
        bindingKey: SurfaceBindingKey,
        isFrozenForDisconnect: Bool
    ) -> Bool {
        guard !isFrozenForDisconnect else { return false }
        let uniqueKey = UniqueFrameKey(
            sessionGeneration: snapshot.session.generation,
            binding: bindingKey,
            frameID: snapshot.frameID
        )
        return stateLock.withLock { state in
            guard state.bindingKey == bindingKey else { return false }
            if state.lastSubmittedUniqueKey == uniqueKey {
                return false
            }
            state.lastSubmittedUniqueKey = uniqueKey
            return true
        }
    }

    /// 当某次提交的 `MTLDrawable.presentedTime <= 0`（如窗口首次上屏前的首帧或短暂被遮挡）被门禁拒绝时，
    /// 仅在当前仍为同一 `(generation, binding, frameID)` 时释放去重占位，允许后续真正可见的绘制重试获取真实上屏时间，
    /// 避免静止画面因首帧无显示时间戳而被永久卡死。
    public func releaseUnpresentedSubmissionClaim(
        snapshot: FrameSnapshot,
        bindingKey: SurfaceBindingKey
    ) {
        let uniqueKey = UniqueFrameKey(
            sessionGeneration: snapshot.session.generation,
            binding: bindingKey,
            frameID: snapshot.frameID
        )
        stateLock.withLock { state in
            if state.bindingKey == bindingKey && state.lastSubmittedUniqueKey == uniqueKey {
                state.lastSubmittedUniqueKey = nil
            }
        }
    }

    public func setViewTransform(zoomScale: Double, panOffset: CGPoint) {
        stateLock.withLock { state in
            state.zoomScale = max(0.25, zoomScale)
            state.panOffset = panOffset
        }
    }

    public var renderedDrawCount: UInt64 {
        stateLock.withLock { $0.renderedDrawCount }
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    /// 离线无窗口原生 Metal 纹理渲染入口：与 `MTKView.draw(in:)` 共用同一套着色器、纹理缓存、几何 Uniform 与最终代次门禁，
    /// 不创建任何桌面 `NSWindow` 或抢占系统焦点，供离线逐帧观测真实 GPU 渲染结果与清屏状态。
    @discardableResult
    public func renderToTexture(
        _ targetTexture: MTLTexture,
        viewportSize: CGSize
    ) -> FrameSnapshot? {
        let passDescriptor = MTLRenderPassDescriptor()
        passDescriptor.colorAttachments[0].texture = targetTexture
        passDescriptor.colorAttachments[0].loadAction = .clear
        passDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0.06, green: 0.09, blue: 0.14, alpha: 1.0)
        passDescriptor.colorAttachments[0].storeAction = .store

        return renderCommitLock.withLockUnchecked {
            let current = stateLock.withLock { state in
                (
                    slot: state.frameSlot,
                    bindingKey: state.bindingKey,
                    zoomScale: state.zoomScale,
                    panOffset: state.panOffset,
                    minimumGeneration: state.minimumSessionGeneration
                )
            }
            guard !current.slot.isRenderingPaused || current.slot.readLatest() == nil,
                  let commandBuffer = commandQueue.makeCommandBuffer() else {
                return nil
            }
            guard let encoded = encodeRenderPass(
                descriptor: passDescriptor,
                viewportSize: viewportSize,
                commandBuffer: commandBuffer,
                current: (
                    slot: current.slot,
                    bindingKey: current.bindingKey,
                    zoomScale: current.zoomScale,
                    panOffset: current.panOffset,
                    minimumGeneration: current.minimumGeneration
                )
            ) else { return nil }
            let holdUntilComplete = RetainedGPUResources(encoded.retainedObjects)
            commandBuffer.addCompletedHandler { _ in
                withExtendedLifetime(holdUntilComplete) {}
            }
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            return encoded.drawnSnapshot
        }
    }

    public func draw(in view: MTKView) {
        let needsAttach = displayHostLock.withLockUnchecked { box in
            box.hostView == nil && box.hostLayer == nil
        }
        if needsAttach {
            attachDisplayView(view)
        }
        let viewportSize = view.bounds.size
        guard let drawable = view.currentDrawable,
              let renderPassDescriptor = view.currentRenderPassDescriptor else {
            return
        }
        submitDisplayDraw(
            presentable: CAMetalPresentableDrawableAdapter(drawable),
            renderPassDescriptor: renderPassDescriptor,
            viewportSize: viewportSize
        )
    }

    /// 执行一次面向显示层的渲染提交（`MTKView.draw(in:)` 与离线在途上屏探针共用完全一致的提交、栅栏与上屏回调逻辑）。
    @discardableResult
    public func submitDisplayDraw(
        presentable: any MetalPresentableDrawable,
        renderPassDescriptor: MTLRenderPassDescriptor,
        viewportSize: CGSize
    ) -> Bool {
        renderCommitLock.withLockUnchecked {
            let current = stateLock.withLock { state in
                (
                    slot: state.frameSlot,
                    bindingKey: state.bindingKey,
                    onPresented: state.onPresented,
                    zoomScale: state.zoomScale,
                    panOffset: state.panOffset,
                    minimumGeneration: state.minimumSessionGeneration
                )
            }
            guard !current.slot.isRenderingPaused || current.slot.readLatest() == nil else {
                return false
            }

            renderPassDescriptor.colorAttachments[0].loadAction = .clear
            renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0.06, green: 0.09, blue: 0.14, alpha: 1.0)
            renderPassDescriptor.colorAttachments[0].storeAction = .store

            guard let commandBuffer = commandQueue.makeCommandBuffer() else {
                return false
            }

            let effectiveMinGen = max(current.minimumGeneration, current.slot.minimumAcceptedSessionGeneration)
            guard let encoded = encodeRenderPass(
                descriptor: renderPassDescriptor,
                viewportSize: viewportSize,
                commandBuffer: commandBuffer,
                current: (
                    slot: current.slot,
                    bindingKey: current.bindingKey,
                    zoomScale: current.zoomScale,
                    panOffset: current.panOffset,
                    minimumGeneration: current.minimumGeneration
                )
            ) else {
                return false
            }
            let drawnSnapshot = encoded.drawnSnapshot
            let retainedObjects = encoded.retainedObjects

            let submissionSeq = stateLock.withLock { state -> UInt64 in
                state.submissionSequence &+= 1
                let seq = state.submissionSequence
                let kind: SubmittedPassKind = if let drawnSnapshot {
                    .frame(drawnSnapshot)
                } else {
                    .clear(effectiveMinGeneration: effectiveMinGen)
                }
                state.inFlightPasses.append(
                    SubmittedPass(
                        sequence: seq,
                        bindingKey: current.bindingKey,
                        kind: kind
                    )
                )
                if state.inFlightPasses.count > 16 {
                    state.inFlightPasses.removeFirst(state.inFlightPasses.count - 16)
                }
                return seq
            }

            // 仅在非冻结态且为唯一新帧 `(session.generation, binding, frameID)` 时登记回执提交：
            // - `submittedAt` 在 `commandBuffer.present(drawable)` 前写入；
            // - `presentedAt` 严格取自 `presentedDrawable.presentedTime`（不可用时保持 `nil`，绝不用回调到达时间冒充）；
            // - 30fps 重绘同一 15fps 帧不重复上报回执，模拟掉线冻结期不上报旧代次回执。
            let slot = current.slot
            let bindingKey = current.bindingKey
            let callback = current.onPresented
            let claimedSubmissionAt: UInt64? = {
                guard let drawnSnapshot,
                      let bindingKey,
                      claimUniqueSubmissionIfNeeded(
                          snapshot: drawnSnapshot,
                          bindingKey: bindingKey,
                          isFrozenForDisconnect: slot.isFrozenForDisconnect
                      ) else {
                    return nil
                }
                let submittedAt = max(clock.nowNanoseconds(), drawnSnapshot.producedAtNanoseconds)
                slot.recordSubmitted(
                    frameID: drawnSnapshot.frameID,
                    producedAtNanoseconds: drawnSnapshot.producedAtNanoseconds,
                    submittedAtNanoseconds: submittedAt
                )
                return submittedAt
            }()

            presentable.addPresentedHandler { [weak self] drawablePresentedTime in
                guard let self else { return }
                self.handleDrawablePresented(
                    submissionSeq: submissionSeq,
                    drawnSnapshot: drawnSnapshot,
                    effectiveMinGeneration: effectiveMinGen,
                    slot: slot,
                    bindingKey: bindingKey,
                    claimedSubmittedAtNanoseconds: claimedSubmissionAt,
                    drawablePresentedTime: drawablePresentedTime,
                    onPresented: callback
                )
            }

            presentable.encodePresent(on: commandBuffer)

            // 保留纹理与像素缓冲引用直至 GPU 渲染完成。
            let holdUntilComplete = RetainedGPUResources(retainedObjects)
            commandBuffer.addCompletedHandler { _ in
                withExtendedLifetime(holdUntilComplete) {}
            }
            commandBuffer.commit()
            return true
        }
    }

    private func handleDrawablePresented(
        submissionSeq: UInt64,
        drawnSnapshot: FrameSnapshot?,
        effectiveMinGeneration: UInt64,
        slot: LatestFrameSlot,
        bindingKey: SurfaceBindingKey?,
        claimedSubmittedAtNanoseconds: UInt64?,
        drawablePresentedTime: CFTimeInterval,
        onPresented: (@Sendable (PresentationReceipt) -> Void)?
    ) {
        let confirmedPresentedAt = Self.convertDrawablePresentedTimeToNanoseconds(drawablePresentedTime)
        let slotMinGen = slot.minimumAcceptedSessionGeneration

        let decision = stateLock.withLock { state -> (allowReceipt: Bool, didChangeOcclusion: Bool) in
            if confirmedPresentedAt != nil {
                state.inFlightPasses.removeAll { $0.sequence <= submissionSeq }
                if submissionSeq >= state.latestConfirmedPresentedSeq {
                    state.latestConfirmedPresentedSeq = submissionSeq
                    state.latestObservedDrawableSeq = max(state.latestObservedDrawableSeq, submissionSeq)
                    if let drawnSnapshot {
                        state.underlyingPresentedContent = .frame(drawnSnapshot, sequence: submissionSeq)
                    } else {
                        state.underlyingPresentedContent = .clear(
                            effectiveMinGeneration: effectiveMinGeneration,
                            sequence: submissionSeq
                        )
                    }
                }
            } else {
                state.inFlightPasses.removeAll { $0.sequence == submissionSeq }
                if let drawnSnapshot, submissionSeq >= state.latestObservedDrawableSeq {
                    state.latestObservedDrawableSeq = submissionSeq
                    state.underlyingPresentedContent = .frame(drawnSnapshot, sequence: submissionSeq)
                }
            }

            let activeMinGen = max(state.minimumSessionGeneration, slotMinGen)
            let matchesCurrentBinding = (state.bindingKey == bindingKey)
            let passedInvalidationFence = (submissionSeq > state.invalidationFenceSeq)
            let generationRemainsValid: Bool = if let drawnSnapshot {
                drawnSnapshot.session.generation >= activeMinGen
            } else {
                effectiveMinGeneration >= activeMinGen
            }

            var didChangeOcclusion = false
            if confirmedPresentedAt != nil,
               matchesCurrentBinding,
               passedInvalidationFence,
               generationRemainsValid,
               state.isDisplayOccluded {
                state.isDisplayOccluded = false
                state.occlusionRevision &+= 1
                didChangeOcclusion = true
            }

            let allowReceipt = matchesCurrentBinding && passedInvalidationFence && generationRemainsValid
            return (allowReceipt, didChangeOcclusion)
        }

        if decision.didChangeOcclusion {
            syncDisplayIsolationOnMainThread()
        }

        guard let drawnSnapshot,
              let bindingKey,
              let submittedAt = claimedSubmittedAtNanoseconds,
              decision.allowReceipt else {
            return
        }

        let callbackObservedAt = clock.nowNanoseconds()
        let receipt = Self.makePresentationReceipt(
            binding: bindingKey,
            snapshot: drawnSnapshot,
            submittedAtNanoseconds: submittedAt,
            drawablePresentedTime: drawablePresentedTime,
            callbackObservedAtNanoseconds: callbackObservedAt
        )
        if receipt.presentedAtNanoseconds == nil {
            releaseUnpresentedSubmissionClaim(snapshot: drawnSnapshot, bindingKey: bindingKey)
        }
        slot.recordPresented(receipt)
        onPresented?(receipt)
    }

    private func encodeRenderPass(
        descriptor: MTLRenderPassDescriptor,
        viewportSize: CGSize,
        commandBuffer: MTLCommandBuffer,
        current: (
            slot: LatestFrameSlot,
            bindingKey: SurfaceBindingKey?,
            zoomScale: Double,
            panOffset: CGPoint,
            minimumGeneration: UInt64
        )
    ) -> (drawnSnapshot: FrameSnapshot?, retainedObjects: [AnyObject])? {
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
            return nil
        }

        var retainedObjects: [AnyObject] = []
        var drawnSnapshot: FrameSnapshot? = nil
        let effectiveMinGen = max(current.minimumGeneration, current.slot.minimumAcceptedSessionGeneration)

        if !current.slot.isRenderingPaused, let presented = current.slot.readLatest(),
           presented.snapshot.session.deviceID == current.slot.deviceID,
           presented.snapshot.session.generation >= effectiveMinGen,
           (current.bindingKey == nil || current.bindingKey?.deviceID == presented.snapshot.session.deviceID) {
            let viewport = SurfaceViewport(
                boundsSize: viewportSize,
                zoomScale: current.zoomScale,
                panOffset: current.panOffset,
                isTopLeftOrigin: true
            )

            if let resources = encodeFrameDraw(encoder: encoder, viewport: viewport, presented: presented) {
                retainedObjects = resources
                drawnSnapshot = presented.snapshot
                stateLock.withLock { $0.displayedSnapshot = presented.snapshot }
            }
        }

        if drawnSnapshot == nil {
            stateLock.withLock { state in
                state.displayedSnapshot = nil
            }
        }

        encoder.endEncoding()
        return (drawnSnapshot, retainedObjects)
    }

    /// 查询当前绑定槽位与绑定键下可由渲染器立即绘制的帧快照（若槽位为空、已暂停或设备不匹配则返回 nil）。
    public var currentRenderableSnapshot: FrameSnapshot? {
        let current = stateLock.withLock { state in
            (slot: state.frameSlot, bindingKey: state.bindingKey)
        }
        guard !current.slot.isRenderingPaused,
              let presented = current.slot.readLatest(),
              presented.snapshot.session.generation >= stateLock.withLock({ $0.minimumSessionGeneration }),
              presented.snapshot.session.deviceID == current.slot.deviceID,
              (current.bindingKey == nil || current.bindingKey?.deviceID == presented.snapshot.session.deviceID) else {
            return nil
        }
        return presented.snapshot
    }

    private func encodeVideoPass(
        renderPassDescriptor: MTLRenderPassDescriptor,
        commandBuffer: MTLCommandBuffer,
        viewportSize: CGSize,
        slot: LatestFrameSlot,
        bindingKey: SurfaceBindingKey?,
        zoomScale: Double,
        panOffset: CGPoint
    ) -> (drawnSnapshot: FrameSnapshot?, contentRect: CGRect?, retainedObjects: [AnyObject])? {
        renderPassDescriptor.colorAttachments[0].loadAction = .clear
        renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0.06, green: 0.09, blue: 0.14, alpha: 1.0)
        renderPassDescriptor.colorAttachments[0].storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            return nil
        }

        var retainedObjects: [AnyObject] = []
        var drawnSnapshot: FrameSnapshot? = nil
        var resolvedContentRect: CGRect? = nil

        if let presented = slot.readLatest(),
           presented.snapshot.session.generation >= stateLock.withLock({ $0.minimumSessionGeneration }),
           presented.snapshot.session.deviceID == slot.deviceID,
           (bindingKey == nil || bindingKey?.deviceID == presented.snapshot.session.deviceID) {
            let viewport = SurfaceViewport(
                boundsSize: viewportSize,
                zoomScale: zoomScale,
                panOffset: panOffset,
                isTopLeftOrigin: true
            )
            if let encoded = encodeFrameDraw(encoder: encoder, viewport: viewport, presented: presented) {
                retainedObjects.append(contentsOf: encoded)
                drawnSnapshot = presented.snapshot
                resolvedContentRect = CoordinateMapper.transformedContentRect(in: viewport, frame: presented.snapshot)
            }
        }

        encoder.endEncoding()
        return (drawnSnapshot, resolvedContentRect, retainedObjects)
    }

    /// 使用与原生窗口完全相同的生产 Metal 着色器与坐标管线，在纯内存共享纹理上执行一次渲染（不创建任何 NSWindow）。
    public func renderOffscreen(viewportSize: CGSize) -> OffscreenRenderedFrame? {
        renderCommitLock.withLockUnchecked {
            let current = stateLock.withLock { state in
                (
                    slot: state.frameSlot,
                    bindingKey: state.bindingKey,
                    zoomScale: state.zoomScale,
                    panOffset: state.panOffset
                )
            }
            guard !current.slot.isRenderingPaused else { return nil }
            let texW = max(1, Int(viewportSize.width.rounded(.toNearestOrAwayFromZero)))
            let texH = max(1, Int(viewportSize.height.rounded(.toNearestOrAwayFromZero)))
            let texDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: texW,
                height: texH,
                mipmapped: false
            )
            texDesc.storageMode = .shared
            texDesc.usage = [.renderTarget, .shaderRead]
            guard let targetTexture = device.makeTexture(descriptor: texDesc),
                  let commandBuffer = commandQueue.makeCommandBuffer() else {
                return nil
            }

            let passDesc = MTLRenderPassDescriptor()
            passDesc.colorAttachments[0].texture = targetTexture
            guard let encoded = encodeVideoPass(
                renderPassDescriptor: passDesc,
                commandBuffer: commandBuffer,
                viewportSize: viewportSize,
                slot: current.slot,
                bindingKey: current.bindingKey,
                zoomScale: current.zoomScale,
                panOffset: current.panOffset
            ) else {
                return nil
            }

            let holdUntilComplete = RetainedGPUResources(encoded.retainedObjects)
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            withExtendedLifetime(holdUntilComplete) {}

            return OffscreenRenderedFrame(
                texture: targetTexture,
                viewportSize: viewportSize,
                boundDeviceID: current.bindingKey?.deviceID ?? current.slot.deviceID,
                drawnSnapshot: encoded.drawnSnapshot,
                contentRect: encoded.contentRect
            )
        }
    }

    public func renderOffscreen(
        viewport: SurfaceViewport,
        scaleFactor: CGFloat = 1.0
    ) throws -> OffscreenPixelFrame {
        try renderCommitLock.withLockUnchecked {
            guard viewport.boundsSize.width > 0,
                  viewport.boundsSize.height > 0,
                  scaleFactor.isFinite,
                  scaleFactor > 0 else {
                throw MetalRendererError.invalidOffscreenDimensions(viewport.boundsSize)
            }

            let pixelWidth = max(1, Int((viewport.boundsSize.width * scaleFactor).rounded()))
            let pixelHeight = max(1, Int((viewport.boundsSize.height * scaleFactor).rounded()))
            let useSharedStorage = device.hasUnifiedMemory

            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: pixelWidth,
                height: pixelHeight,
                mipmapped: false
            )
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = useSharedStorage ? .shared : .managed

            guard let targetTexture = device.makeTexture(descriptor: descriptor) else {
                throw MetalRendererError.offscreenTextureCreationFailed
            }

            let passDescriptor = MTLRenderPassDescriptor()
            passDescriptor.colorAttachments[0].texture = targetTexture
            passDescriptor.colorAttachments[0].loadAction = .clear
            passDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0.06, green: 0.09, blue: 0.14, alpha: 1.0)
            passDescriptor.colorAttachments[0].storeAction = .store

            guard let commandBuffer = commandQueue.makeCommandBuffer(),
                  let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
                throw MetalRendererError.commandBufferExecutionFailed
            }

            let current = stateLock.withLock { state in
                (slot: state.frameSlot, bindingKey: state.bindingKey)
            }

            var retainedObjects: [AnyObject] = []
            var drawnSnapshot: FrameSnapshot? = nil
            var contentRectPoints: CGRect? = nil

            if !current.slot.isRenderingPaused, let presented = current.slot.readLatest(),
               presented.snapshot.session.generation >= stateLock.withLock({ $0.minimumSessionGeneration }),
               presented.snapshot.session.deviceID == current.slot.deviceID,
               (current.bindingKey == nil || current.bindingKey?.deviceID == presented.snapshot.session.deviceID) {
                if let encoded = encodeFrameDraw(encoder: encoder, viewport: viewport, presented: presented) {
                    retainedObjects.append(contentsOf: encoded)
                    drawnSnapshot = presented.snapshot
                    contentRectPoints = CoordinateMapper.transformedContentRect(in: viewport, frame: presented.snapshot)
                }
            }

            encoder.endEncoding()

            if !useSharedStorage, let blit = commandBuffer.makeBlitCommandEncoder() {
                blit.synchronize(resource: targetTexture)
                blit.endEncoding()
            }

            let holdUntilComplete = RetainedGPUResources(retainedObjects)
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            withExtendedLifetime(holdUntilComplete) {}

            guard commandBuffer.status == .completed else {
                throw MetalRendererError.commandBufferExecutionFailed
            }

            let bytesPerRow = pixelWidth * 4
            var bgraBytes = [UInt8](repeating: 0, count: bytesPerRow * pixelHeight)
            bgraBytes.withUnsafeMutableBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                targetTexture.getBytes(
                    baseAddress,
                    bytesPerRow: bytesPerRow,
                    from: MTLRegionMake2D(0, 0, pixelWidth, pixelHeight),
                    mipmapLevel: 0
                )
            }

            let contentRectPixels: CGRect? = contentRectPoints.map { rect in
                let scaleX = CGFloat(pixelWidth) / viewport.boundsSize.width
                let scaleY = CGFloat(pixelHeight) / viewport.boundsSize.height
                return CGRect(
                    x: rect.minX * scaleX,
                    y: rect.minY * scaleY,
                    width: rect.width * scaleX,
                    height: rect.height * scaleY
                )
            }

            return OffscreenPixelFrame(
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                bytesPerRow: bytesPerRow,
                bgraBytes: bgraBytes,
                viewportSize: viewport.boundsSize,
                scaleFactor: scaleFactor,
                contentRectInPoints: contentRectPoints,
                contentRectInPixels: contentRectPixels,
                snapshot: drawnSnapshot
            )
        }
    }

    private func encodeFrameDraw(
        encoder: MTLRenderCommandEncoder,
        viewport: SurfaceViewport,
        presented: PresentedFrame
    ) -> [AnyObject]? {
        guard var uniforms = Self.makeUniforms(
            viewport: viewport,
            frame: presented.snapshot,
            pixelBuffer: presented.pixelBuffer
        ) else {
            return nil
        }

        let pixelFormat = CVPixelBufferGetPixelFormatType(presented.pixelBuffer)
        var retained: [AnyObject] = []

        if pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
            pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
            guard let (yTexRef, cbcrTexRef, yTex, cbcrTex) = makeNV12Textures(pixelBuffer: presented.pixelBuffer) else {
                return nil
            }
            retained.append(presented)
            retained.append(yTexRef)
            retained.append(cbcrTexRef)

            encoder.setRenderPipelineState(nv12PipelineState)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<MetalVideoUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<MetalVideoUniforms>.stride, index: 0)
            encoder.setFragmentTexture(yTex, index: 0)
            encoder.setFragmentTexture(cbcrTex, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        } else if pixelFormat == kCVPixelFormatType_32BGRA {
            guard let (texRef, texture) = makeBGRATexture(pixelBuffer: presented.pixelBuffer) else {
                return nil
            }
            retained.append(presented)
            retained.append(texRef)

            encoder.setRenderPipelineState(bgraPipelineState)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<MetalVideoUniforms>.stride, index: 0)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        } else {
            return nil
        }

        stateLock.withLock { state in
            state.lastPresentedFrameID = presented.snapshot.frameID
            state.renderedDrawCount &+= 1
        }
        return retained
    }

    /// 计算与 CoordinateMapper 完全一致的绘制 Uniforms（同时可供离线单测核对几何一致性）。
    public static func makeUniforms(
        viewport: SurfaceViewport,
        frame: FrameSnapshot,
        pixelBuffer: CVPixelBuffer?
    ) -> MetalVideoUniforms? {
        guard viewport.boundsSize.width > 0, viewport.boundsSize.height > 0,
              let rect = CoordinateMapper.transformedContentRect(in: viewport, frame: frame) else {
            return nil
        }

        let normRect = SIMD4<Float>(
            Float(rect.minX / viewport.boundsSize.width),
            Float(rect.minY / viewport.boundsSize.height),
            Float(rect.width / viewport.boundsSize.width),
            Float(rect.height / viewport.boundsSize.height)
        )
        let cropRect = SIMD4<Float>(
            Float(frame.activeCrop.x),
            Float(frame.activeCrop.y),
            Float(frame.activeCrop.width),
            Float(frame.activeCrop.height)
        )
        let rotationSteps: Int32
        switch frame.orientation {
        case .portrait0, .unknown: rotationSteps = 0
        case .landscape90: rotationSteps = 1
        case .portrait180: rotationSteps = 2
        case .landscape270: rotationSteps = 3
        }

        let colorSpaceMode = detectColorSpaceMode(pixelBuffer: pixelBuffer)
        return MetalVideoUniforms(
            viewportRect: normRect,
            activeCrop: cropRect,
            rotationSteps: rotationSteps,
            colorSpaceMode: colorSpaceMode,
            cornerRadiusNorm: 0,
            aspectRatio: Float(frame.displayContentPixelSize.aspectRatio)
        )
    }

    private static func detectColorSpaceMode(pixelBuffer: CVPixelBuffer?) -> Int32 {
        guard let pixelBuffer else { return 0 }
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let isFullRange = (pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        let matrixAttachment = CVBufferCopyAttachment(
            pixelBuffer,
            kCVImageBufferYCbCrMatrixKey,
            nil
        ) as? String
        let isBT601 = (matrixAttachment == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String))

        switch (isBT601, isFullRange) {
        case (false, false): return 0
        case (false, true): return 1
        case (true, false): return 2
        case (true, true): return 3
        }
    }

    private func makeBGRATexture(pixelBuffer: CVPixelBuffer) -> (CVMetalTexture, MTLTexture)? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            .bgra8Unorm,
            width,
            height,
            0,
            &cvTexture
        )
        guard status == kCVReturnSuccess, let cvTexture, let mtlTexture = CVMetalTextureGetTexture(cvTexture) else {
            return nil
        }
        return (cvTexture, mtlTexture)
    }

    private func makeNV12Textures(pixelBuffer: CVPixelBuffer) -> (CVMetalTexture, CVMetalTexture, MTLTexture, MTLTexture)? {
        let yWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let yHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let uvWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let uvHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)

        var yRef: CVMetalTexture?
        var uvRef: CVMetalTexture?

        let yStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            .r8Unorm,
            yWidth,
            yHeight,
            0,
            &yRef
        )
        let uvStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            .rg8Unorm,
            uvWidth,
            uvHeight,
            1,
            &uvRef
        )
        guard yStatus == kCVReturnSuccess, uvStatus == kCVReturnSuccess,
              let yRef, let uvRef,
              let yTex = CVMetalTextureGetTexture(yRef),
              let uvTex = CVMetalTextureGetTexture(uvRef) else {
            return nil
        }
        return (yRef, uvRef, yTex, uvTex)
    }

    private static func loadShaderLibrary(device: MTLDevice) throws -> MTLLibrary {
        if let defaultLib = try? device.makeDefaultLibrary(bundle: Bundle.module) {
            return defaultLib
        }
        if let shaderURL = Bundle.module.url(forResource: "VideoShaders", withExtension: "metal"),
           let source = try? String(contentsOf: shaderURL, encoding: .utf8) {
            return try device.makeLibrary(source: source, options: nil)
        }
        throw MetalRendererError.shaderCompilationFailed("无法从 Media 资源包加载 VideoShaders.metal")
    }
}
