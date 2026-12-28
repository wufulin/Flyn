import AppKit
import DeviceCore
import Media
import MetalKit
import SwiftUI

/// AppKit 交互承载视图：托管 MetalKit 渲染面，严格保证“先同步失效旧凭据并注册新绑定，再重绑渲染器与启用 MTKView”（P0-3）。
final class InteractiveMetalHostView: NSView {
    typealias SurfaceBindCallback = (SurfaceBindingKey, MetalVideoRenderer?, @escaping (SurfaceBindingKey) -> Void) -> Void

    let surfaceID: UUID = UUID()
    let mtkView: MTKView
    private let renderer: MetalVideoRenderer?

    private(set) var boundDeviceID: UUID
    private(set) var boundWindowID: WorkspaceWindowID
    private(set) var frameSlot: LatestFrameSlot
    private(set) var boundRebindEpoch: UInt64
    private(set) var bindingGeneration: UInt64 = 1
    private(set) var currentBindingKey: SurfaceBindingKey

    var zoomScale: Double = 1.0 {
        didSet {
            renderer?.setViewTransform(zoomScale: zoomScale, panOffset: .zero)
        }
    }

    var onBindSurface: SurfaceBindCallback?
    var onFramePresented: (@Sendable (PresentationReceipt) -> Void)?
    var onPointerDown: ((UUID, CGPoint, SurfaceViewport, Int) -> Void)?
    var onPointerDragged: ((UUID, CGPoint, SurfaceViewport) -> Void)?
    var onPointerUp: ((UUID, CGPoint, SurfaceViewport) -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    var onPointerMoved: ((CGPoint?, SurfaceViewport) -> Void)?

    private var trackingArea: NSTrackingArea?
    private var isPointerDown = false

    init(
        windowID: WorkspaceWindowID,
        deviceID: UUID,
        frameSlot: LatestFrameSlot,
        rebindEpoch: UInt64 = 0,
        onBindSurface: SurfaceBindCallback?,
        onFramePresented: (@Sendable (PresentationReceipt) -> Void)?
    ) {
        self.boundWindowID = windowID
        self.boundDeviceID = deviceID
        self.frameSlot = frameSlot
        self.boundRebindEpoch = rebindEpoch
        self.onBindSurface = onBindSurface
        self.onFramePresented = onFramePresented

        let initialKey = SurfaceBindingKey(
            windowID: windowID.rawValue,
            surfaceID: surfaceID,
            bindingGeneration: 1,
            deviceID: deviceID
        )
        self.currentBindingKey = initialKey

        let device = MTLCreateSystemDefaultDevice()
        self.mtkView = MTKView(frame: .zero, device: device)
        self.mtkView.colorPixelFormat = .bgra8Unorm
        self.mtkView.clearColor = MTLClearColor(red: 0.06, green: 0.09, blue: 0.14, alpha: 1.0)
        self.mtkView.preferredFramesPerSecond = 30
        self.mtkView.enableSetNeedsDisplay = false
        // P0-3：初始化阶段保持暂停且不挂载 delegate，直到同步注册新 SurfaceBindingKey 完成后再启用渲染。
        self.mtkView.isPaused = true
        self.mtkView.translatesAutoresizingMaskIntoConstraints = false

        if let device,
           let created = try? MetalVideoRenderer(
               device: device,
               frameSlot: frameSlot,
               bindingKey: nil,
               onPresented: nil
           ) {
            self.renderer = created
        } else {
            self.renderer = nil
        }

        super.init(frame: .zero)
        wantsLayer = true
        addSubview(mtkView)
        renderer?.attachDisplayView(mtkView)
        NSLayoutConstraint.activate([
            mtkView.leadingAnchor.constraint(equalTo: leadingAnchor),
            mtkView.trailingAnchor.constraint(equalTo: trailingAnchor),
            mtkView.topAnchor.constraint(equalTo: topAnchor),
            mtkView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        let activateRenderer: (SurfaceBindingKey) -> Void = { [weak self] boundKey in
            guard let self else { return }
            self.renderer?.rebind(
                frameSlot: frameSlot,
                bindingKey: boundKey,
                onPresented: onFramePresented
            )
            self.mtkView.delegate = self.renderer
            self.mtkView.isPaused = false
        }

        if let onBindSurface {
            onBindSurface(initialKey, renderer, activateRenderer)
        } else {
            activateRenderer(initialKey)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 修复 SwiftUI 复用 NSView 时未重绑帧槽、初始化/重绑先后竞态（P0-3）与快速 A→B→A 合并刷新同槽失绑（②B）：
    /// 调用 `DeviceCore.SurfaceRebindTracker.needsRebind` 同时比对窗口、设备、帧槽实例与单设备 `rebindEpoch`，
    /// 只要任一变化即先暂停 MTKView、递增绑定代次、清空旧按压，经共享协调器同步失效旧凭据并注册新绑定，再重绑 Metal 渲染器。
    func rebindIfNeeded(
        windowID: WorkspaceWindowID,
        deviceID: UUID,
        frameSlot: LatestFrameSlot,
        rebindEpoch: UInt64,
        onBindSurface: SurfaceBindCallback?,
        onFramePresented: (@Sendable (PresentationReceipt) -> Void)?
    ) {
        self.onBindSurface = onBindSurface
        self.onFramePresented = onFramePresented

        let currentDescriptor = SurfaceRebindDescriptor(
            windowID: self.boundWindowID,
            deviceID: self.boundDeviceID,
            frameSlotID: ObjectIdentifier(self.frameSlot),
            rebindEpoch: self.boundRebindEpoch
        )
        let nextDescriptor = SurfaceRebindDescriptor(
            windowID: windowID,
            deviceID: deviceID,
            frameSlotID: ObjectIdentifier(frameSlot),
            rebindEpoch: rebindEpoch
        )

        guard SurfaceRebindTracker.needsRebind(current: currentDescriptor, next: nextDescriptor) else {
            return
        }

        self.mtkView.isPaused = true
        self.isPointerDown = false
        self.boundWindowID = windowID
        self.boundDeviceID = deviceID
        self.frameSlot = frameSlot
        self.boundRebindEpoch = rebindEpoch
        self.bindingGeneration &+= 1

        let newKey = SurfaceBindingKey(
            windowID: windowID.rawValue,
            surfaceID: surfaceID,
            bindingGeneration: bindingGeneration,
            deviceID: deviceID
        )
        self.currentBindingKey = newKey

        let applyRendererRebind: (SurfaceBindingKey) -> Void = { [weak self] boundKey in
            guard let self else { return }
            self.renderer?.rebind(
                frameSlot: frameSlot,
                bindingKey: boundKey,
                onPresented: onFramePresented
            )
            self.mtkView.delegate = self.renderer
            let hasHostWindow = (self.window != nil)
            self.mtkView.isPaused = !hasHostWindow
            // 当切换到尚无首帧的新设备或重开已清空旧帧的窗口时，立即提交一次清屏绘制，消除下一 VSync 前的旧画面残影。
            if hasHostWindow && frameSlot.readLatest() == nil {
                self.mtkView.draw()
            }
        }

        if let onBindSurface {
            onBindSurface(newKey, renderer, applyRendererRebind)
        } else {
            applyRendererRebind(newKey)
        }
    }

    /// P1-R2-2：旧窗口卸载/移除视图时立即停绘并清空按压，防止残留视图继续提交旧窗口呈现回执。
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            teardownSurface()
        } else if mtkView.delegate == nil, let renderer {
            renderer.attachDisplayView(mtkView)
            mtkView.delegate = renderer
            mtkView.isPaused = false
        }
    }

    func teardownSurface() {
        isPointerDown = false
        mtkView.isPaused = true
        mtkView.delegate = nil
        renderer?.detachDisplayView(mtkView)
    }

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    private func currentViewport() -> SurfaceViewport {
        SurfaceViewport(
            boundsSize: bounds.size,
            zoomScale: zoomScale,
            panOffset: .zero,
            isTopLeftOrigin: true
        )
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
        onPointerMoved?(nil, currentViewport())
    }

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        onPointerMoved?(local, currentViewport())
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        isPointerDown = true
        onPointerDown?(surfaceID, local, currentViewport(), event.clickCount)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isPointerDown else { return }
        let local = convert(event.locationInWindow, from: nil)
        let viewport = currentViewport()
        onPointerDragged?(surfaceID, local, viewport)
        onPointerMoved?(local, viewport)
    }

    override func mouseUp(with event: NSEvent) {
        guard isPointerDown else { return }
        isPointerDown = false
        let local = convert(event.locationInWindow, from: nil)
        onPointerUp?(surfaceID, local, currentViewport())
    }
}

/// SwiftUI 包装器，将 Metal 视频画布嵌入工作区布局，确保画布初始化、快速 A→B→A 合并重用与窗口卸载时可靠同步。
struct DeviceMetalSurfaceView: NSViewRepresentable {
    let windowID: WorkspaceWindowID
    let deviceID: UUID
    let frameSlot: LatestFrameSlot
    let rebindEpoch: UInt64
    let zoomScale: Double
    let onBindSurface: InteractiveMetalHostView.SurfaceBindCallback
    let onFramePresented: @Sendable (PresentationReceipt) -> Void
    let onPointerDown: (UUID, CGPoint, SurfaceViewport, Int) -> Void
    let onPointerDragged: (UUID, CGPoint, SurfaceViewport) -> Void
    let onPointerUp: (UUID, CGPoint, SurfaceViewport) -> Void
    let onHoverChanged: (Bool) -> Void
    let onPointerMoved: (CGPoint?, SurfaceViewport) -> Void

    func makeNSView(context: Context) -> InteractiveMetalHostView {
        let view = InteractiveMetalHostView(
            windowID: windowID,
            deviceID: deviceID,
            frameSlot: frameSlot,
            rebindEpoch: rebindEpoch,
            onBindSurface: onBindSurface,
            onFramePresented: onFramePresented
        )
        view.zoomScale = zoomScale
        view.onPointerDown = onPointerDown
        view.onPointerDragged = onPointerDragged
        view.onPointerUp = onPointerUp
        view.onHoverChanged = onHoverChanged
        view.onPointerMoved = onPointerMoved
        return view
    }

    func updateNSView(_ nsView: InteractiveMetalHostView, context: Context) {
        nsView.rebindIfNeeded(
            windowID: windowID,
            deviceID: deviceID,
            frameSlot: frameSlot,
            rebindEpoch: rebindEpoch,
            onBindSurface: onBindSurface,
            onFramePresented: onFramePresented
        )
        nsView.zoomScale = zoomScale
        nsView.onPointerDown = onPointerDown
        nsView.onPointerDragged = onPointerDragged
        nsView.onPointerUp = onPointerUp
        nsView.onHoverChanged = onHoverChanged
        nsView.onPointerMoved = onPointerMoved
    }

    static func dismantleNSView(_ nsView: InteractiveMetalHostView, coordinator: ()) {
        nsView.teardownSurface()
    }
}
