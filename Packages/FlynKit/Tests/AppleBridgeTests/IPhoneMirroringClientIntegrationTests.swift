import AppKit
@testable import AppleBridge
import CoreGraphics
import CoreMedia
import CoreVideo
import DeviceCore
import Foundation
import Media
import Metal
import MetalKit
import QuartzCore
import Testing
import VideoToolbox
import os

// MARK: - 脱敏媒体样本编码与原生 Metal 离屏渲染观测辅助（零桌面弹窗、零焦点抢占、零真机触碰）

private enum MirroringSampleSessionTag: Equatable, Sendable {
    case sessionA
    case sessionB
}

private enum DetectedMarkerColor: String, Equatable, Sendable {
    case clearBackground
    case red
    case green
    case blue
    case yellow
    case cyan
    case magenta
    case brightWhite
    case darkBitZero
    case slateFill
    case other
}

private struct NativeRenderedObservation: Equatable, Sendable {
    let drawnSnapshot: FrameSnapshot?
    let isCompletelyCleared: Bool
    let activeBoundingBox: CGRect?
    let topLeftCorner: DetectedMarkerColor
    let topRightCorner: DetectedMarkerColor
    let bottomLeftCorner: DetectedMarkerColor
    let bottomRightCorner: DetectedMarkerColor
    let detectedSession: MirroringSampleSessionTag?
    let detectedFrameSequence: Int?

    var measuredAspectRatio: Double? {
        guard let box = activeBoundingBox, box.width > 0, box.height > 0 else { return nil }
        return Double(box.width / box.height)
    }

    var hasValidUprightOrientationMarkers: Bool {
        topLeftCorner == .red &&
            topRightCorner == .green &&
            bottomLeftCorner == .blue &&
            bottomRightCorner == .yellow
    }
}

/// 生成带会话标识、4 位二进制帧序号与四象限非对称方向色块的脱敏 H.264 媒体样本，无需任何个人录屏或外部媒体文件。
private enum SanitizedIPhoneMirroringFixture {
    // 典型 iPhone 9:19.5 (6:13) 脱敏缩放尺寸：在 910×650 视口下竖屏有效区精确为 300×650，横屏精确为 910×420。
    static let portraitSourceSize = PixelSize(width: 360, height: 780)
    static let landscapeSourceSize = PixelSize(width: 780, height: 360)
    static let verificationViewportSize = CGSize(width: 910, height: 650)

    /// 构造单帧压缩样本。
    /// - 当 `orientationEncoding == .unrotatedBuffer(rotationToDisplay: rot)` 时，按 iPhone `DisplayService` 真实行为保持原始缓冲尺寸不变（如 360×780），
    ///   对源像素预置 `rot` 的逆变换，确保仅当原生渲染管线恰好应用一次 `rot` 时四象限方向标记才还原为正立 `TL=红, TR=绿, BL=蓝, BR=黄`。
    /// - 当 `orientationEncoding == .preRotatedBuffer(visualOrientation: visual)` 时，源缓冲已旋转为目标展示宽高（如横屏 780×360），
    ///   原生客户端必须禁止二次叠加旋转。
    static func makeEncodedSample(
        sessionTag: MirroringSampleSessionTag,
        frameSequence: UInt64,
        orientationEncoding: IPhoneMirroringFrameOrientationEncoding = .unrotatedBuffer(rotationToDisplay: .portrait0),
        ptsNanoseconds: UInt64? = nil
    ) throws -> IPhoneMirroringEncodedSample {
        let bufferSize: PixelSize
        let visualSize: PixelSize
        let inverseRotationForRawBuffer: VideoOrientation

        switch orientationEncoding {
        case .unrotatedBuffer(let rot):
            bufferSize = portraitSourceSize
            visualSize = rot.isLandscapeRotation ? portraitSourceSize.swapped : portraitSourceSize
            inverseRotationForRawBuffer = rot
        case .preRotatedBuffer(let visual):
            visualSize = visual.isLandscapeRotation ? landscapeSourceSize : portraitSourceSize
            bufferSize = visualSize
            inverseRotationForRawBuffer = .portrait0
        }

        let rawPixelBuffer = try makeSanitizedBGRAPixelBuffer(
            rawBufferSize: bufferSize,
            visualSize: visualSize,
            requiredDisplayRotation: inverseRotationForRawBuffer,
            sessionTag: sessionTag,
            frameSequence: Int(frameSequence)
        )
        let pts = ptsNanoseconds ?? (frameSequence * 33_333_333)
        let annexBPayload = try encodeSingleH264IDR(pixelBuffer: rawPixelBuffer, size: bufferSize, ptsNanoseconds: pts)

        let unit = EncodedVideoUnit(
            codec: .h264,
            framing: .annexB,
            payload: annexBPayload,
            presentationTimestampNanoseconds: pts,
            isConfig: false,
            isKeyframe: true
        )
        return IPhoneMirroringEncodedSample(
            sampleSequence: frameSequence,
            unit: unit,
            orientationEncoding: orientationEncoding,
            activeCrop: .full
        )
    }

    private static func makeSanitizedBGRAPixelBuffer(
        rawBufferSize: PixelSize,
        visualSize: PixelSize,
        requiredDisplayRotation: VideoOrientation,
        sessionTag: MirroringSampleSessionTag,
        frameSequence: Int
    ) throws -> CVPixelBuffer {
        var pbOut: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            rawBufferSize.width,
            rawBufferSize.height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pbOut
        )
        let pb = try #require(status == kCVReturnSuccess ? pbOut : nil)

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        let base = try #require(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let w = rawBufferSize.width
        let h = rawBufferSize.height
        _ = visualSize

        for y in 0..<h {
            let srcV = (Double(y) + 0.5) / Double(h)
            let rowPtr = base.advanced(by: y * bytesPerRow)
            for x in 0..<w {
                let srcU = (Double(x) + 0.5) / Double(w)
                // VideoShaders.metal 将展示 UV 经 rotateDisplayUVToSource 映射到源纹理 UV：
                // steps=0: src = (u, v)          => u = srcU,       v = srcV
                // steps=1: src = (v, 1 - u)      => u = 1 - srcV,   v = srcU
                // steps=2: src = (1 - u, 1 - v)  => u = 1 - srcU,   v = 1 - srcV
                // steps=3: src = (1 - v, u)      => u = srcV,       v = 1 - srcU
                let visualU: Double
                let visualV: Double
                switch requiredDisplayRotation {
                case .portrait0, .unknown:
                    visualU = srcU
                    visualV = srcV
                case .landscape90:
                    visualU = 1.0 - srcV
                    visualV = srcU
                case .portrait180:
                    visualU = 1.0 - srcU
                    visualV = 1.0 - srcV
                case .landscape270:
                    visualU = srcV
                    visualV = 1.0 - srcU
                }

                let rgb = sampleVisualPattern(u: visualU, v: visualV, sessionTag: sessionTag, frameSequence: frameSequence)
                let px = rowPtr.advanced(by: x * 4)
                px[0] = rgb.b
                px[1] = rgb.g
                px[2] = rgb.r
                px[3] = 255
            }
        }
        return pb
    }

    private static func sampleVisualPattern(
        u: Double,
        v: Double,
        sessionTag: MirroringSampleSessionTag,
        frameSequence: Int
    ) -> (r: UInt8, g: UInt8, b: UInt8) {
        // 1. 四角非对称方向标记块（各占 22% × 22%，远大于 YUV420 2×2 色度宏块，硬解无混色）：
        //    左上 = 红，右上 = 绿，左下 = 蓝，右下 = 黄
        if u < 0.22 && v < 0.22 {
            return (238, 24, 24) // Red (TL)
        }
        if u > 0.78 && v < 0.22 {
            return (22, 228, 36) // Green (TR)
        }
        if u < 0.22 && v > 0.78 {
            return (24, 56, 242) // Blue (BL)
        }
        if u > 0.78 && v > 0.78 {
            return (242, 228, 20) // Yellow (BR)
        }

        // 2. 中部左侧会话代次标记块：会话 A = 青色 (Cyan)，会话 B = 品红 (Magenta)
        if u >= 0.10 && u <= 0.44 && v >= 0.38 && v <= 0.62 {
            switch sessionTag {
            case .sessionA:
                return (18, 226, 236) // Cyan
            case .sessionB:
                return (232, 28, 226) // Magenta
            }
        }

        // 3. 中部右侧 4 位二进制帧序号条（支持 1..15 帧逐帧唯一像素核对）
        if u >= 0.52 && u < 0.92 && v >= 0.38 && v <= 0.62 {
            let bitIndex = min(3, max(0, Int(((u - 0.52) / 0.40) * 4.0)))
            let isOne = ((frameSequence >> bitIndex) & 1) == 1
            return isOne ? (246, 246, 246) : (36, 38, 44)
        }

        // 4. 有效画面底色（中灰蓝，与 Metal 清屏底色 (15, 23, 36) 有 >65 的亮度差，用于精确测量有效画面像素边界）
        return (96, 112, 144)
    }

    private static func encodeSingleH264IDR(
        pixelBuffer: CVPixelBuffer,
        size: PixelSize,
        ptsNanoseconds: UInt64
    ) throws -> Data {
        var compressionSession: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(size.width),
            height: Int32(size.height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &compressionSession
        )
        let session = try #require(createStatus == noErr ? compressionSession : nil)
        defer { VTCompressionSessionInvalidate(session) }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: 12_000_000 as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(session)

        let outLock = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let props: CFDictionary = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        let pts = CMTime(value: Int64(ptsNanoseconds), timescale: 1_000_000_000)

        let encodeStatus = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: props,
            infoFlagsOut: nil
        ) { status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer else { return }
            var nalUnits: [Data] = []
            if let desc = CMSampleBufferGetFormatDescription(sampleBuffer) {
                var count = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    desc,
                    parameterSetIndex: 0,
                    parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil,
                    parameterSetCountOut: &count,
                    nalUnitHeaderLengthOut: nil
                )
                for idx in 0..<count {
                    var ptr: UnsafePointer<UInt8>?
                    var len = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        desc,
                        parameterSetIndex: idx,
                        parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &len,
                        parameterSetCountOut: nil,
                        nalUnitHeaderLengthOut: nil
                    ) == noErr, let ptr, len > 0 {
                        nalUnits.append(Data(bytes: ptr, count: len))
                    }
                }
            }
            if let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) {
                let length = CMBlockBufferGetDataLength(dataBuffer)
                guard length > 0 else { return }
                var data = Data(count: length)
                let status = data.withUnsafeMutableBytes { bytes in
                    CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length, destination: bytes.baseAddress!)
                }
                if status == noErr, let slices = try? VideoBitstreamParser.splitLengthPrefixedNALUnits(data) {
                    nalUnits.append(contentsOf: slices)
                }
            }
            guard !nalUnits.isEmpty else { return }
            let annexB = VideoBitstreamParser.makeAnnexBData(from: nalUnits)
            outLock.withLock { $0 = annexB }
        }
        #expect(encodeStatus == noErr)
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        return try #require(outLock.withLock { $0 })
    }
}

/// 离屏原生 Metal 渲染观测器：直接使用生产 `MetalVideoRenderer` 将 `LatestFrameSlot` 绘制到共享内存 `MTLTexture`，
/// 逐帧读回真实 GPU 像素测量有效画面边界（不含留白黑边）、四象限方向色块、会话标识与帧序号。
private final class OffscreenNativeMetalDisplayProbe {
    let renderer: MetalVideoRenderer
    let texture: MTLTexture
    let viewportSize: CGSize
    private var readbackBytes: [UInt8]
    private let bytesPerRow: Int

    init(
        frameSlot: LatestFrameSlot,
        bindingKey: SurfaceBindingKey,
        viewportSize: CGSize = SanitizedIPhoneMirroringFixture.verificationViewportSize
    ) throws {
        let mtlDevice = try #require(MTLCreateSystemDefaultDevice(), "当前主机缺少可用 Metal 设备")
        self.renderer = try MetalVideoRenderer(
            device: mtlDevice,
            frameSlot: frameSlot,
            bindingKey: bindingKey
        )
        let width = Int(viewportSize.width)
        let height = Int(viewportSize.height)
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        self.texture = try #require(mtlDevice.makeTexture(descriptor: desc))
        self.viewportSize = viewportSize
        self.bytesPerRow = width * 4
        self.readbackBytes = [UInt8](repeating: 0, count: bytesPerRow * height)
    }

    func renderAndObserve() -> NativeRenderedObservation {
        let drawn = renderer.renderToTexture(texture, viewportSize: viewportSize)
        return Self.inspectTexture(texture, into: &readbackBytes, bytesPerRow: bytesPerRow, drawnSnapshot: drawn)
    }

    static func inspectTexture(
        _ texture: MTLTexture,
        drawnSnapshot: FrameSnapshot? = nil
    ) -> NativeRenderedObservation {
        let bpr = texture.width * 4
        var buffer = [UInt8](repeating: 0, count: bpr * texture.height)
        return inspectTexture(texture, into: &buffer, bytesPerRow: bpr, drawnSnapshot: drawnSnapshot)
    }

    private static func inspectTexture(
        _ texture: MTLTexture,
        into readbackBytes: inout [UInt8],
        bytesPerRow: Int,
        drawnSnapshot drawn: FrameSnapshot?
    ) -> NativeRenderedObservation {
        let width = texture.width
        let height = texture.height

        readbackBytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.getBytes(
                base,
                bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0
            )
        }

        // MetalVideoRenderer 清屏背景色为 MTLClearColor(0.06, 0.09, 0.14, 1.0) ≈ RGB(15, 23, 36)。
        var minX = width
        var minY = height
        var maxX = -1
        var maxY = -1

        for y in 0..<height {
            let rowOffset = y * bytesPerRow
            for x in 0..<width {
                let idx = rowOffset + x * 4
                let b = Int(readbackBytes[idx])
                let g = Int(readbackBytes[idx + 1])
                let r = Int(readbackBytes[idx + 2])
                if !Self.isClearBackground(r: r, g: g, b: b) {
                    if x < minX { minX = x }
                    if y < minY { minY = y }
                    if x > maxX { maxX = x }
                    if y > maxY { maxY = y }
                }
            }
        }

        guard maxX >= minX, maxY >= minY else {
            return NativeRenderedObservation(
                drawnSnapshot: drawn,
                isCompletelyCleared: true,
                activeBoundingBox: nil,
                topLeftCorner: .clearBackground,
                topRightCorner: .clearBackground,
                bottomLeftCorner: .clearBackground,
                bottomRightCorner: .clearBackground,
                detectedSession: nil,
                detectedFrameSequence: nil
            )
        }

        let box = CGRect(
            x: CGFloat(minX),
            y: CGFloat(minY),
            width: CGFloat(maxX - minX + 1),
            height: CGFloat(maxY - minY + 1)
        )

        func sampleInActiveBox(u: Double, v: Double) -> DetectedMarkerColor {
            let px = min(width - 1, max(0, Int((Double(box.minX) + u * Double(box.width)).rounded())))
            let py = min(height - 1, max(0, Int((Double(box.minY) + v * Double(box.height)).rounded())))
            let idx = py * bytesPerRow + px * 4
            let b = Int(readbackBytes[idx])
            let g = Int(readbackBytes[idx + 1])
            let r = Int(readbackBytes[idx + 2])
            return Self.classifyColor(r: r, g: g, b: b)
        }

        let tl = sampleInActiveBox(u: 0.10, v: 0.10)
        let tr = sampleInActiveBox(u: 0.90, v: 0.10)
        let bl = sampleInActiveBox(u: 0.10, v: 0.90)
        let br = sampleInActiveBox(u: 0.90, v: 0.90)

        let sessionColor = sampleInActiveBox(u: 0.27, v: 0.50)
        let sessionTag: MirroringSampleSessionTag? = {
            switch sessionColor {
            case .cyan: return .sessionA
            case .magenta: return .sessionB
            default: return nil
            }
        }()

        var decodedSeq = 0
        var bitsValid = true
        for bit in 0..<4 {
            let bitU = 0.52 + (Double(bit) + 0.5) * (0.40 / 4.0)
            let c = sampleInActiveBox(u: bitU, v: 0.50)
            if c == .brightWhite {
                decodedSeq |= (1 << bit)
            } else if c != .darkBitZero {
                bitsValid = false
            }
        }

        return NativeRenderedObservation(
            drawnSnapshot: drawn,
            isCompletelyCleared: false,
            activeBoundingBox: box,
            topLeftCorner: tl,
            topRightCorner: tr,
            bottomLeftCorner: bl,
            bottomRightCorner: br,
            detectedSession: sessionTag,
            detectedFrameSequence: bitsValid ? decodedSeq : nil
        )
    }

    /// 校验有效画面矩形之外的留白/黑边区域全部保持纯净清屏背景色（无上一段方向的残留像素）。
    func verifyMarginsOutsideActiveBoxAreCleared(_ box: CGRect, insetTolerance: Int = 2) -> Bool {
        let width = texture.width
        let height = texture.height
        let leftLimit = max(0, Int(box.minX.rounded()) - insetTolerance)
        let rightStart = min(width, Int(box.maxX.rounded()) + insetTolerance)
        let topLimit = max(0, Int(box.minY.rounded()) - insetTolerance)
        let bottomStart = min(height, Int(box.maxY.rounded()) + insetTolerance)

        for y in stride(from: 0, to: height, by: 4) {
            for x in stride(from: 0, to: width, by: 4) {
                let inMargin = (x < leftLimit) || (x >= rightStart) || (y < topLimit) || (y >= bottomStart)
                guard inMargin else { continue }
                let idx = y * bytesPerRow + x * 4
                let b = Int(readbackBytes[idx])
                let g = Int(readbackBytes[idx + 1])
                let r = Int(readbackBytes[idx + 2])
                if !Self.isClearBackground(r: r, g: g, b: b) {
                    return false
                }
            }
        }
        return true
    }

    private static func isClearBackground(r: Int, g: Int, b: Int) -> Bool {
        abs(r - 15) <= 10 && abs(g - 23) <= 10 && abs(b - 36) <= 10
    }

    private static func classifyColor(r: Int, g: Int, b: Int) -> DetectedMarkerColor {
        if isClearBackground(r: r, g: g, b: b) { return .clearBackground }
        if r > 175 && g < 85 && b < 85 { return .red }
        if g > 165 && r < 90 && b < 95 { return .green }
        if b > 175 && r < 85 && g < 110 { return .blue }
        if r > 175 && g > 165 && b < 90 { return .yellow }
        if g > 165 && b > 175 && r < 90 { return .cyan }
        if r > 170 && b > 165 && g < 95 { return .magenta }
        if r > 205 && g > 205 && b > 205 { return .brightWhite }
        if r < 75 && g < 75 && b < 85 { return .darkBitZero }
        if r >= 70 && r <= 135 && g >= 85 && g <= 150 && b >= 115 && b <= 185 { return .slateFill }
        return .other
    }
}

/// 可控异步解码提交暂扣器：允许测试暂扣已通过接收代次检查并已完成硬件解码的帧，在中断、恢复或停止后按指定顺序逐帧释放。
private final class HeldCommitCallbackController: @unchecked Sendable {
    struct HeldFrame {
        let presentedFrame: PresentedFrame
        let commit: @Sendable () -> Bool
    }

    private let lock = OSAllocatedUnfairLock(initialState: (holdEnabled: false, held: [HeldFrame]()))

    func setHoldingEnabled(_ enabled: Bool) {
        lock.withLock { $0.holdEnabled = enabled }
    }

    var heldCount: Int {
        lock.withLock { $0.held.count }
    }

    func install(on decoder: VideoToolboxDecoder) {
        decoder.setFrameCommitInterceptor { [weak self] frame, commit in
            guard let self else {
                _ = commit()
                return
            }
            let shouldHold = self.lock.withLock { state -> Bool in
                guard state.holdEnabled else { return false }
                state.held.append(HeldFrame(presentedFrame: frame, commit: commit))
                return true
            }
            if !shouldHold {
                _ = commit()
            }
        }
    }

    @discardableResult
    func releaseOldestHeldFrame() -> (frame: PresentedFrame, published: Bool)? {
        let item = lock.withLock { state -> HeldFrame? in
            guard !state.held.isEmpty else { return nil }
            return state.held.removeFirst()
        }
        guard let item else { return nil }
        let published = item.commit()
        return (item.presentedFrame, published)
    }
}

@Suite("FLY-009 iPhone 投屏在原生客户端的接入验收测试（AC-01 ~ AC-07）")
struct IPhoneMirroringClientIntegrationTests {

    private func makeMirroringHarness(
        controlMode: IPhoneMirroringControlMode = .noControlChannel(),
        initialConnection: (any ControlConnection)? = nil,
        clock: ManualClock = ManualClock(initialNanoseconds: 10_000_000_000),
        initialScreenLockState: ScreenLockState = .defaultUnknown
    ) throws -> (
        controller: IPhoneMirroringSessionController,
        displayProbe: OffscreenNativeMetalDisplayProbe,
        commitGate: HeldCommitCallbackController,
        record: DeviceRecord
    ) {
        let record = DeviceRecord(
            platform: .iOS,
            verifiedIdentity: DeviceIdentityToken(verifiedIdentifier: "SIM-IPHONE-FLY009"),
            displayName: "模拟 iPhone 15",
            transport: .airPlay
        )
        let controller = IPhoneMirroringSessionController(
            record: record,
            controlMode: controlMode,
            initialConnection: initialConnection,
            clock: clock,
            initialScreenLockState: initialScreenLockState
        )
        let bindingKey = SurfaceBindingKey(
            windowID: "window.device.\(record.id.uuidString)",
            surfaceID: UUID(),
            bindingGeneration: 1,
            deviceID: record.id
        )
        let displayProbe = try OffscreenNativeMetalDisplayProbe(
            frameSlot: controller.frameSlot,
            bindingKey: bindingKey
        )
        controller.attachRenderer(displayProbe.renderer)

        let commitGate = HeldCommitCallbackController()
        commitGate.install(on: controller.decoder)
        return (controller, displayProbe, commitGate, record)
    }

    @Test("AC-01：原生工作区绑定模拟会话，窗口帧槽离屏读回 A1，暂停期间仍清屏")
    @MainActor
    func workspaceRendersFirstFrameAndClearsWhilePaused() async throws {
        let workspace = WorkspaceViewModel()
        defer { workspace.shutdownOfflineProducers() }
        let record = DeviceRecord(platform: .iOS, displayName: "模拟投屏", transport: .airPlay)
        let mirror = IPhoneMirroringSessionController(record: record)
        let sink = await mirror.connect()
        workspace.attachIPhoneMirroringSession(mirror)
        workspace.attachIPhoneMirroringSession(IPhoneMirroringSessionController(record: record))
        workspace.syncPublishedStateFromController()
        let entry = try #require(workspace.devices(in: .device(record.id)).first)
        #expect(workspace.isDeviceWindowOpen(record.id))
        #expect(entry.session === mirror.session)
        #expect(entry.frameSlot === mirror.frameSlot)
        let key = SurfaceBindingKey(windowID: WorkspaceWindowID.device(record.id).rawValue,
                                    surfaceID: UUID(), bindingGeneration: 1, deviceID: record.id)
        var bound: SurfaceBindingKey?
        workspace.handleSurfaceBind(key, windowID: .device(record.id)) { bound = $0 }
        #expect(mirror.session.currentSnapshot.expectedSurfaceBinding == key)
        let probe = try OffscreenNativeMetalDisplayProbe(frameSlot: entry.frameSlot, bindingKey: #require(bound))
        workspace.toggleSimulatedDisconnect(for: record.id)
        #expect(!entry.frameSlot.isFrozenForDisconnect)
        let sample = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 1)
        #expect(await mirror.deliverSample(sample, via: sink))
        let image = probe.renderAndObserve()
        #expect(image.detectedSession == .sessionA)
        #expect(image.detectedFrameSequence == 1)
        #expect(image.hasValidUprightOrientationMarkers)
        let drawn = try #require(image.drawnSnapshot)
        // 独立的模拟回执只验证路由，不把离屏读回当作真实上屏。
        let receipt = PresentationReceipt(
            binding: key, session: drawn.session, frameID: drawn.frameID, geometryID: drawn.geometryID,
            producedAtNanoseconds: drawn.producedAtNanoseconds,
            presentedAtNanoseconds: drawn.producedAtNanoseconds + 1
        )
        let wrongGeometry = PresentationReceipt(
            binding: key, session: drawn.session, frameID: drawn.frameID, geometryID: drawn.geometryID + 1,
            producedAtNanoseconds: drawn.producedAtNanoseconds,
            presentedAtNanoseconds: drawn.producedAtNanoseconds + 1
        )
        await workspace.routePresentation(wrongGeometry)
        #expect(mirror.session.currentSnapshot.activePresentation == nil)
        await workspace.routePresentation(receipt)
        #expect(mirror.session.currentSnapshot.activePresentation?.binding == key)
        entry.frameSlot.setRenderingPaused(true)
        await mirror.stop()
        await workspace.routePresentation(receipt)
        #expect(mirror.session.currentSnapshot.activePresentation == nil)
        #expect(probe.renderAndObserve().isCompletelyCleared)
        #expect(probe.renderer.displayedSnapshot == nil)
        entry.frameSlot.setRenderingPaused(false)
        let restarted = await mirror.connect()
        #expect(restarted.boundSession.generation > sink.boundSession.generation)
        #expect(await mirror.deliverSample(sample, via: restarted))
        await workspace.routePresentation(receipt)
        #expect(mirror.session.currentSnapshot.activePresentation == nil)
        #expect(probe.renderAndObserve().drawnSnapshot?.session == restarted.boundSession)
        entry.frameSlot.setRenderingPaused(true)
        await mirror.interrupt()
        #expect(probe.renderAndObserve().isCompletelyCleared)
    }

    @Test("重复连接在等待首帧时也必须淘汰旧入口，旧清理不得终止新会话")
    func reconnectBeforeFirstFrameRejectsOldSink() async throws {
        let (controller, _, _, _) = try makeMirroringHarness()
        let a = await controller.connect()
        let b = await controller.connect()
        #expect(b.boundSession.generation > a.boundSession.generation)
        await controller.performScopedClear(throughGeneration: a.boundSession.generation)
        #expect(controller.session.currentSnapshot.session == b.boundSession)
        let sample = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionB, frameSequence: 1)
        #expect(!a.deliverAndWaitForDecode(sample))
        #expect(await controller.deliverSample(sample, via: b))
    }

    @Test("连接与恢复在提交前挂起，停止后恢复执行不得复活", arguments: [false, true])
    func stopSupersedesPendingConnection(recovering: Bool) async throws {
        let (controller, _, _, _) = try makeMirroringHarness()
        if recovering {
            _ = await controller.connect()
            await controller.interrupt()
        }
        let stale = await controller.beginConnection(recovering: recovering) {
            await controller.stop()
        }
        #expect(controller.currentSnapshot.lifecycleState.isStopped)
        #expect(controller.session.currentSnapshot.videoState.isStopped)
        let sample = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 1)
        #expect(!stale.deliverAndWaitForDecode(sample))
        #expect(controller.frameSlot.readLatest() == nil)
    }

    @Test("旧会话的控制证明与迟到元数据不能授权新代次，无帧时不构造中心点输入")
    func staleProofAndUnmappedPointersCannotAuthorizeRecovery() async throws {
        let profile = CoreDeviceIdentityProfile(
            verifiedIdentity: DeviceIdentityToken(verifiedIdentifier: "SIM-IPHONE-FLY009"),
            modelIdentifier: "iPhone15,4", displayName: "模拟 iPhone", developerModeEnabled: true,
            ddiMounted: true, indigoHIDAvailable: true, displayServiceAvailable: true
        )
        let clock = ManualClock(initialNanoseconds: 10_000_000_000)
        let connection = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let proof = BindingProof(connectionToken: "offline-A", verifiedAtNanoseconds: 0)
        let (controller, _, _, record) = try makeMirroringHarness(
            controlMode: .verifiedControlChannel(route: .routeBUnifiedCoreDevice, profile: profile, proof: proof),
            initialConnection: connection,
            clock: clock,
            initialScreenLockState: .unlocked
        )
        let router = InputRouter(clock: clock)
        router.register(session: controller.session)
        let a = await controller.connect()
        let intents = OSAllocatedUnfairLock(initialState: 0)
        controller.session.inputExecutor.setAfterCriticalSectionHook { _, _ in intents.withLock { $0 += 1 } }
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 360, height: 780))
        let tap = router.sendTap(to: record.id, viewPoint: .zero, viewport: viewport, pinnedGeometryID: 1)
        let down = router.beginGesture(on: record.id, viewPoint: .zero, viewport: viewport, pinnedGeometryID: 1)
        #expect(!tap.wasDispatched && !down.1.wasDispatched)
        #expect(intents.withLock { $0 } == 0)
        let sample = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 1)
        #expect(await controller.deliverSample(sample, via: a))
        #expect(controller.session.currentSnapshot.controlState.isReady)
        let prior = try #require(controller.frameSlot.readLatest()?.snapshot)
        let b = await controller.recover()
        #expect(!controller.currentSnapshot.controlMode.isControlVerified)
        #expect(await controller.deliverSample(sample, via: b))
        #expect(await controller.syncSnapshotToDeviceSessionIfNeeded(prior) == false)
        await controller.performScopedClear(throughGeneration: a.boundSession.generation)
        #expect(controller.session.currentSnapshot.session == b.boundSession)
        #expect(controller.session.currentSnapshot.latestFrame?.session == b.boundSession)
        #expect(!controller.session.currentSnapshot.controlState.isReady)
        #expect(connection.committedRecords.isEmpty)
    }

    @Test("PR #35 Round 1 回归（P0-3 / P1-2）：旧同机证明不得安装到后挂/替换的新连接 B，后续帧不得覆盖显式 disableControl")
    func pr35Round1ProofBoundToVerifiedConnectionAndFramesNeverOverrideDisableControl() async throws {
        let profile = CoreDeviceIdentityProfile(
            verifiedIdentity: DeviceIdentityToken(verifiedIdentifier: "SIM-IPHONE-R1"),
            modelIdentifier: "iPhone15,4", displayName: "模拟 iPhone R1", developerModeEnabled: true,
            ddiMounted: true, indigoHIDAvailable: true, displayServiceAvailable: true
        )
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 360, height: 780))
        let sample1 = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 1)
        let sample2 = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 2)

        // 1. P0-3a：verifiedControlChannel(proofA) + initialConnection=nil -> 后挂 B + 真帧 -> 自动降级为未核验，B 收到 0 写入
        do {
            let clock = ManualClock(initialNanoseconds: 10_000_000_000)
            let proofA = BindingProof(connectionToken: "proof-A-nil", verifiedAtNanoseconds: clock.nowNanoseconds())
            let (controller, _, _, record) = try makeMirroringHarness(
                controlMode: .verifiedControlChannel(route: .routeBUnifiedCoreDevice, profile: profile, proof: proofA),
                initialConnection: nil,
                clock: clock,
                initialScreenLockState: .unlocked
            )
            #expect(controller.currentSnapshot.controlMode.isControlVerified == false)
            let connB = ReplayControlConnection(initiallyOpen: true, clock: clock)
            #expect(controller.session.attachControlConnection(connB) != nil)
            let sink = await controller.connect()
            #expect(await controller.deliverSample(sample1, via: sink))

            #expect(controller.session.currentPermitSnapshot.bindingProof == nil)
            #expect(controller.session.currentSnapshot.controlState.isReady == false)
            let router = InputRouter(clock: clock)
            router.register(session: controller.session)
            #expect(!router.sendTap(to: record.id, viewPoint: CGPoint(x: 180, y: 390), viewport: viewport).wasDispatched)
            #expect(connB.committedRecords.isEmpty)
        }

        // 2. P0-3b：verifiedControlChannel(proofA) + connA -> 替换为 connB -> 真帧不得把 proofA 安装到 connB
        do {
            let clock = ManualClock(initialNanoseconds: 20_000_000_000)
            let proofA = BindingProof(connectionToken: "proof-A-replace", verifiedAtNanoseconds: clock.nowNanoseconds())
            let connA = ReplayControlConnection(initiallyOpen: true, clock: clock)
            let (controller, _, _, record) = try makeMirroringHarness(
                controlMode: .verifiedControlChannel(route: .routeBUnifiedCoreDevice, profile: profile, proof: proofA),
                initialConnection: connA,
                clock: clock,
                initialScreenLockState: .unlocked
            )
            let sink = await controller.connect()
            let connB = ReplayControlConnection(initiallyOpen: true, clock: clock)
            #expect(controller.session.attachControlConnection(connB) != nil)
            #expect(await controller.deliverSample(sample1, via: sink))

            #expect(controller.currentSnapshot.controlMode.isControlVerified == false)
            #expect(controller.session.currentPermitSnapshot.bindingProof == nil)
            #expect(controller.session.currentSnapshot.controlState.isReady == false)
            let router = InputRouter(clock: clock)
            router.register(session: controller.session)
            #expect(!router.sendTap(to: record.id, viewPoint: CGPoint(x: 180, y: 390), viewport: viewport).wasDispatched)
            #expect(connA.committedRecords.isEmpty && connB.committedRecords.isEmpty)
        }

        // 3. P1-2：同一已核验连接首帧启控后显式 disableControl，后续帧绝不得把 .disabled 改回 .ready
        do {
            let clock = ManualClock(initialNanoseconds: 30_000_000_000)
            let proofA = BindingProof(connectionToken: "proof-A-disable", verifiedAtNanoseconds: clock.nowNanoseconds())
            let connA = ReplayControlConnection(initiallyOpen: true, clock: clock)
            let (controller, _, _, _) = try makeMirroringHarness(
                controlMode: .verifiedControlChannel(route: .routeBUnifiedCoreDevice, profile: profile, proof: proofA),
                initialConnection: connA,
                clock: clock,
                initialScreenLockState: .unlocked
            )
            let sink = await controller.connect()
            #expect(await controller.deliverSample(sample1, via: sink))
            #expect(controller.session.currentSnapshot.controlState.isReady == true)

            _ = await controller.session.disableControl(reason: "人工显式禁控")
            #expect(controller.session.currentSnapshot.controlState.isReady == false)

            #expect(await controller.deliverSample(sample2, via: sink))
            if case .disabled = controller.session.currentSnapshot.controlState {} else {
                Issue.record("显式禁控后后续帧不得覆盖为 ready，实际：\(controller.session.currentSnapshot.controlState)")
            }
            #expect(controller.session.currentPermitSnapshot.isInputAuthorized == false)
        }
    }

    // MARK: - AC-01：模拟会话连接后等待首帧，送入脱敏首帧后原生渲染结果与样本首帧一致

    @Test("AC-01：模拟 iPhone 投屏会话连接后等待首帧，投递 A1 后原生 Metal 渲染结果与样本首帧一致")
    func ac01_connectAwaitsFirstFrameAndRendersSessionAFirstFrameAccurately() async throws {
        let (controller, displayProbe, _, _) = try makeMirroringHarness()

        // 1. 建立模拟会话 A：首帧到达前处于等待首帧状态，原生渲染画面为空。
        let sinkA = await controller.connect()
        #expect(sinkA.boundSession.generation == 1)
        #expect(controller.currentSnapshot.lifecycleState == .awaitingFirstFrame(session: sinkA.boundSession))
        #expect(controller.session.currentSnapshot.videoState == .waiting)
        #expect(controller.frameSlot.readLatest() == nil)

        let beforeFirstFrame = displayProbe.renderAndObserve()
        #expect(beforeFirstFrame.isCompletelyCleared == true)
        #expect(beforeFirstFrame.drawnSnapshot == nil)
        #expect(displayProbe.renderer.displayedSnapshot == nil)

        // 2. 单独投递带会话 A 标记、帧序号 #1 与四象限非对称方向标记的脱敏样本 A1。
        let sampleA1 = try SanitizedIPhoneMirroringFixture.makeEncodedSample(
            sessionTag: .sessionA,
            frameSequence: 1,
            orientationEncoding: .unrotatedBuffer(rotationToDisplay: .portrait0)
        )
        let acceptedA1 = await controller.deliverSample(sampleA1, via: sinkA)
        #expect(acceptedA1 == true)

        // 3. 核对原生 Metal 渲染结果与样本首帧完全一致（含有效画面区域 300×650、留白清屏与四象限标记）。
        let obsA1 = displayProbe.renderAndObserve()
        #expect(obsA1.isCompletelyCleared == false)
        #expect(obsA1.hasValidUprightOrientationMarkers == true)
        #expect(obsA1.detectedSession == .sessionA)
        #expect(obsA1.detectedFrameSequence == 1)

        let activeBox = try #require(obsA1.activeBoundingBox)
        #expect(abs(activeBox.minX - 305) <= 1 && abs(activeBox.minY - 0) <= 1)
        #expect(abs(activeBox.width - 300) <= 2 && abs(activeBox.height - 650) <= 2)
        #expect(displayProbe.verifyMarginsOutsideActiveBoxAreCleared(activeBox) == true)

        let snap = controller.currentSnapshot
        #expect(snap.lifecycleState == .displaying(
            session: sinkA.boundSession,
            frameID: 1,
            visualOrientation: .portrait0,
            displaySize: PixelSize(width: 360, height: 780)
        ))
        #expect(snap.sessionSnapshot.videoState == .ready)
    }

    // MARK: - AC-02：同一会话内竖屏 -> 横屏 -> 竖屏连续切换，方向标记与源宽高比一致且无二次旋转/旧尺寸残留

    @Test("AC-02：同一会话内连续回放竖屏、横屏、竖屏样本，逐段核对方向标记、有效画面边界宽高比与防重复旋转")
    func ac02_inSessionOrientationSwitchingPreservesMarkersAndRotatedAspectRatio() async throws {
        let portraitAspect = 360.0 / 780.0   // 6:13 ≈ 0.461538
        let landscapeAspect = 780.0 / 360.0  // 13:6 ≈ 2.166667

        // 路径 1：CoreDevice DisplayService 形态（竖向原始缓冲 360×780 + 方向旋转元数据 0° -> 90° -> 0°）
        do {
            let (controller, displayProbe, _, record) = try makeMirroringHarness()
            let sinkA = await controller.connect()

            let segments: [(seq: UInt64, rot: VideoOrientation, expectedRect: CGRect, expectedAspect: Double)] = [
                (1, .portrait0, CGRect(x: 305, y: 0, width: 300, height: 650), portraitAspect),
                (2, .landscape90, CGRect(x: 0, y: 115, width: 910, height: 420), landscapeAspect),
                (3, .portrait0, CGRect(x: 305, y: 0, width: 300, height: 650), portraitAspect)
            ]

            var previousGeometryID: UInt64 = 0
            for seg in segments {
                let sample = try SanitizedIPhoneMirroringFixture.makeEncodedSample(
                    sessionTag: .sessionA,
                    frameSequence: seg.seq,
                    orientationEncoding: .unrotatedBuffer(rotationToDisplay: seg.rot)
                )
                #expect(await controller.deliverSample(sample, via: sinkA) == true)

                let obs = displayProbe.renderAndObserve()
                #expect(obs.hasValidUprightOrientationMarkers == true, "段 #\(seg.seq) (\(seg.rot)) 四角方向标记必须正立且无二次旋转")
                #expect(obs.detectedSession == .sessionA)
                #expect(obs.detectedFrameSequence == Int(seg.seq))

                let box = try #require(obs.activeBoundingBox)
                #expect(abs(box.minX - seg.expectedRect.minX) <= 2)
                #expect(abs(box.minY - seg.expectedRect.minY) <= 2)
                #expect(abs(box.width - seg.expectedRect.width) <= 2)
                #expect(abs(box.height - seg.expectedRect.height) <= 2)
                #expect(displayProbe.verifyMarginsOutsideActiveBoxAreCleared(box) == true, "段 #\(seg.seq) 留白区不得残留上一段方向的画面像素")

                let measuredRatio = try #require(obs.measuredAspectRatio)
                #expect(abs(measuredRatio - seg.expectedAspect) < 0.015)

                let currentGeo = try #require(controller.session.currentSnapshot.latestFrame?.geometryID)
                #expect(currentGeo > previousGeometryID)
                previousGeometryID = currentGeo
                #expect(controller.currentSnapshot.visualOrientation == seg.rot)

                // 同步校验原生无边框设备窗排版引擎计算出的窗口视频区宽高比与当前段源画面一致。
                let desktopLayout = DesktopWindowLayoutEngine.computeLayout(
                    screenVisibleRect: CGRect(x: 0, y: 0, width: 1512, height: 894),
                    layoutMode: .tile,
                    focusedDeviceID: nil,
                    devices: [
                        .init(
                            id: record.id,
                            displayAspectRatio: controller.currentSnapshot.displayAspectRatio ?? 1.0,
                            isOpen: true
                        )
                    ],
                    isConsoleCollapsed: false,
                    captionsVisible: true
                )
                let winVideoRect = try #require(desktopLayout.deviceWindows.first).videoRectInWindow
                let layoutRatio = Double(winVideoRect.width / winVideoRect.height)
                #expect(abs(layoutRatio - seg.expectedAspect) < 0.015)
            }
        }

        // 路径 2：预旋转像素流形态（360×780 竖屏 -> 780×360 已旋转横屏 + 90° 标签 -> 360×780 竖屏），
        // 验证解码器分辨率重建不沿用上一段尺寸，且预旋转像素与方向元数据绝不重复旋转。
        do {
            let (controller, displayProbe, _, _) = try makeMirroringHarness()
            let sinkA = await controller.connect()

            let preRotatedSegments: [(seq: UInt64, enc: IPhoneMirroringFrameOrientationEncoding, expectedVisual: VideoOrientation, expectedRect: CGRect, expectedAspect: Double)] = [
                (1, .preRotatedBuffer(visualOrientation: .portrait0), .portrait0, CGRect(x: 305, y: 0, width: 300, height: 650), portraitAspect),
                (2, .preRotatedBuffer(visualOrientation: .landscape90), .landscape90, CGRect(x: 0, y: 115, width: 910, height: 420), landscapeAspect),
                (3, .preRotatedBuffer(visualOrientation: .portrait0), .portrait0, CGRect(x: 305, y: 0, width: 300, height: 650), portraitAspect)
            ]

            for seg in preRotatedSegments {
                let sample = try SanitizedIPhoneMirroringFixture.makeEncodedSample(
                    sessionTag: .sessionA,
                    frameSequence: seg.seq,
                    orientationEncoding: seg.enc
                )
                #expect(await controller.deliverSample(sample, via: sinkA) == true)

                let obs = displayProbe.renderAndObserve()
                #expect(obs.hasValidUprightOrientationMarkers == true, "预旋转段 #\(seg.seq) 严禁发生方向元数据二次叠加旋转")
                #expect(obs.detectedSession == .sessionA)
                #expect(obs.detectedFrameSequence == Int(seg.seq))
                #expect(controller.currentSnapshot.visualOrientation == seg.expectedVisual)

                let box = try #require(obs.activeBoundingBox)
                #expect(abs(box.width - seg.expectedRect.width) <= 2 && abs(box.height - seg.expectedRect.height) <= 2)
                #expect(displayProbe.verifyMarginsOutsideActiveBoxAreCleared(box) == true)
                let measuredRatio = try #require(obs.measuredAspectRatio)
                #expect(abs(measuredRatio - seg.expectedAspect) < 0.015)
            }
        }
    }

    // MARK: - AC-03：会话中断后清空已显示画面，中断前已通过接收检查的在途帧与中断后迟到帧均不能使画面重现

    @Test("AC-03：显示会话 A 首帧后模拟中断，画面立即清空，释放中断前在途解码回调与投递 A 迟到帧后画面仍持续为空")
    func ac03_interruptionClearsDisplayedFrameAndBlocksInFlightAndLateFramesFromSessionA() async throws {
        let (controller, displayProbe, commitGate, _) = try makeMirroringHarness()
        let sinkA = await controller.connect()
        let sessionA = sinkA.boundSession

        // 1. 显示会话 A 的首帧 A1。
        let sampleA1 = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 1)
        #expect(await controller.deliverSample(sampleA1, via: sinkA) == true)
        let obsA1 = displayProbe.renderAndObserve()
        #expect(obsA1.detectedSession == .sessionA && obsA1.detectedFrameSequence == 1)

        // 2. 开启解码提交暂扣：让 A2 在中断发生前先通过接收入口代次检查并完成 VideoToolbox 解码，暂扣在最终提交前。
        commitGate.setHoldingEnabled(true)
        let sampleA2InFlight = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 2)
        let acceptedAtReception = sinkA.deliverAndWaitForDecode(sampleA2InFlight)
        #expect(acceptedAtReception == true)
        #expect(commitGate.heldCount == 1)

        // 3. 模拟会话 A 中断：先使代次 A 失效，再清空待显示帧与已呈现画面，状态为 .interrupted（区别于 .stopped）。
        await controller.interrupt(reason: "模拟投屏传输中断")
        #expect(controller.currentSnapshot.lifecycleState.isInterrupted == true)
        #expect(controller.currentSnapshot.lifecycleState.isStopped == false)
        #expect(controller.session.currentSnapshot.videoState.isInterrupted == true)
        #expect(controller.frameSlot.readLatest() == nil)
        #expect(displayProbe.renderer.displayedSnapshot == nil)

        let obsAfterInterrupt = displayProbe.renderAndObserve()
        #expect(obsAfterInterrupt.isCompletelyCleared == true)

        // 4. 释放中断前已通过接收检查的 A2 回调，并立即在原生显示端观测：不得出现任何短暂回显，画面保持为空。
        commitGate.setHoldingEnabled(false)
        let releasedA2 = try #require(commitGate.releaseOldestHeldFrame())
        #expect(releasedA2.frame.snapshot.session == sessionA)
        #expect(releasedA2.published == false)
        #expect(await controller.reconcileAfterManualCommitRelease(expectedSession: sessionA) == false)

        let obsAfterInFlightRelease = displayProbe.renderAndObserve()
        #expect(obsAfterInFlightRelease.isCompletelyCleared == true)
        #expect(controller.frameSlot.readLatest() == nil)

        // 5. 再经由会话 A 原帧入口投递迟到帧 A3：在接收入口即被拒绝，原生画面仍保持为空。
        let sampleA3Late = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 3)
        #expect(await controller.deliverSample(sampleA3Late, via: sinkA) == false)
        #expect(controller.currentSnapshot.rejectedStaleReceptionCount == 1)

        let obsAfterLateA3 = displayProbe.renderAndObserve()
        #expect(obsAfterLateA3.isCompletelyCleared == true)
        #expect(controller.session.currentSnapshot.latestFrame == nil)
    }

    // MARK: - AC-04：恢复后建立会话 B，在 B 首帧前后分别投递 A 的帧（及 A 的延迟清屏）均不串帧不误清，B 新帧正常更新

    @Test("AC-04：中断 A 后建立恢复会话 B，B 首帧到达前后释放/投递 A 的迟到帧及延迟 A 清屏均不影响 B，B 新帧正常更新")
    func ac04_recoveryCreatesNewGenerationBRejectsAllStaleAFramesAndDelayedAClearAndDisplaysB() async throws {
        let (controller, displayProbe, commitGate, _) = try makeMirroringHarness()
        let sinkA = await controller.connect()
        let sessionA = sinkA.boundSession

        // 1. 会话 A 显示首帧 A1，并预先暂扣两帧已通过 A 接收检查并解码完成的在途帧（分别用于 B1 前、B1 后释放复现）。
        let sampleA1 = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 1)
        #expect(await controller.deliverSample(sampleA1, via: sinkA) == true)
        #expect(displayProbe.renderAndObserve().detectedSession == .sessionA)

        commitGate.setHoldingEnabled(true)
        let sampleA2Held = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 2)
        let sampleA3Held = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 3)
        #expect(sinkA.deliverAndWaitForDecode(sampleA2Held) == true)
        #expect(sinkA.deliverAndWaitForDecode(sampleA3Held) == true)
        #expect(commitGate.heldCount == 2)
        commitGate.setHoldingEnabled(false)

        // 2. 中断会话 A 并确认清屏。
        await controller.interrupt(reason: "模拟链路断开")
        #expect(displayProbe.renderAndObserve().isCompletelyCleared == true)

        // 3. 建立恢复会话 B（新代次 > A），从空画面等待 B 的首帧。
        let sinkB = await controller.recover()
        let sessionB = sinkB.boundSession
        #expect(sessionB.generation > sessionA.generation)
        #expect(controller.currentSnapshot.lifecycleState == .awaitingFirstFrame(session: sessionB))
        #expect(controller.session.currentSnapshot.videoState == .waiting)
        #expect(displayProbe.renderAndObserve().isCompletelyCleared == true)

        // 4. 在 B 首帧到达前：分别释放 A 的在途解码帧 A2 与投递 A 的新迟到包 A4，断言绝不会被误认成 B 帧，画面持续为空。
        let releasedBeforeB1 = try #require(commitGate.releaseOldestHeldFrame())
        #expect(releasedBeforeB1.frame.snapshot.session == sessionA)
        #expect(releasedBeforeB1.published == false)
        #expect(await controller.reconcileAfterManualCommitRelease(expectedSession: sessionA) == false)
        #expect(displayProbe.renderAndObserve().isCompletelyCleared == true)

        let sampleA4Late = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 4)
        #expect(await controller.deliverSample(sampleA4Late, via: sinkA) == false)
        #expect(controller.currentSnapshot.lifecycleState == .awaitingFirstFrame(session: sessionB))
        #expect(displayProbe.renderAndObserve().isCompletelyCleared == true)

        // 5. 投递会话 B 的首帧 B1：原生显示端立即呈现 B1（品红会话标记 + 帧序号 #1 + 正立四角标记）。
        let sampleB1 = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionB, frameSequence: 1)
        #expect(await controller.deliverSample(sampleB1, via: sinkB) == true)
        let obsB1 = displayProbe.renderAndObserve()
        #expect(obsB1.isCompletelyCleared == false)
        #expect(obsB1.hasValidUprightOrientationMarkers == true)
        #expect(obsB1.detectedSession == .sessionB)
        #expect(obsB1.detectedFrameSequence == 1)

        // 6. 在 B 首帧到达后：
        //    a) 释放 A 的第二条在途解码帧 A3；
        //    b) 投递 A 的迟到包 A5；
        //    c) 执行延迟到达的会话 A 作用域清屏（performScopedClear(throughGeneration: A)）；
        //    每一步均立即在原生显示端观测，断言始终稳定显示 B1，既无 A 短暂闪现、也绝不误清 B1！
        let releasedAfterB1 = try #require(commitGate.releaseOldestHeldFrame())
        #expect(releasedAfterB1.published == false)
        let obsAfterInFlightA3 = displayProbe.renderAndObserve()
        #expect(obsAfterInFlightA3.detectedSession == .sessionB && obsAfterInFlightA3.detectedFrameSequence == 1)

        let sampleA5Late = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 5)
        #expect(await controller.deliverSample(sampleA5Late, via: sinkA) == false)
        let obsAfterLateA5 = displayProbe.renderAndObserve()
        #expect(obsAfterLateA5.detectedSession == .sessionB && obsAfterLateA5.detectedFrameSequence == 1)

        await controller.performScopedClear(throughGeneration: sessionA.generation)
        let obsAfterDelayedAClear = displayProbe.renderAndObserve()
        #expect(obsAfterDelayedAClear.isCompletelyCleared == false)
        #expect(obsAfterDelayedAClear.detectedSession == .sessionB && obsAfterDelayedAClear.detectedFrameSequence == 1)

        // 7. 随后会话 B 的新帧 B2 可正常更新显示。
        let sampleB2 = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionB, frameSequence: 2)
        #expect(await controller.deliverSample(sampleB2, via: sinkB) == true)
        let obsB2 = displayProbe.renderAndObserve()
        #expect(obsB2.hasValidUprightOrientationMarkers == true)
        #expect(obsB2.detectedSession == .sessionB)
        #expect(obsB2.detectedFrameSequence == 2)
    }

    // MARK: - AC-05：回放中主动停止投屏后清空画面，保留停止状态区别，已排队帧与后续帧均不能恢复画面

    @Test("AC-05：回放中主动停止投屏立即清空画面并进入 stopped 状态，释放已排队帧后仍保持停止且画面持续为空")
    func ac05_activeStopClearsDisplayDistinguishesStoppedStateAndBlocksQueuedFrames() async throws {
        let (controller, displayProbe, commitGate, _) = try makeMirroringHarness()
        let sinkA = await controller.connect()

        let sampleA1 = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 1)
        #expect(await controller.deliverSample(sampleA1, via: sinkA) == true)
        #expect(displayProbe.renderAndObserve().detectedFrameSequence == 1)

        // 预先在停止前排入并解码一帧已排队回调 A2（暂扣在提交边界）。
        commitGate.setHoldingEnabled(true)
        let sampleA2Queued = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 2)
        #expect(sinkA.deliverAndWaitForDecode(sampleA2Queued) == true)
        #expect(commitGate.heldCount == 1)
        commitGate.setHoldingEnabled(false)

        // 在回放中主动停止投屏。
        await controller.stop(reason: "操作者主动停止投屏")

        // 核对停止态与中断态严格区分，且画面已立即清空。
        let snapAfterStop = controller.currentSnapshot
        #expect(snapAfterStop.lifecycleState.isStopped == true)
        #expect(snapAfterStop.lifecycleState.isInterrupted == false)
        #expect(snapAfterStop.sessionSnapshot.videoState.isStopped == true)
        #expect(snapAfterStop.sessionSnapshot.videoState.isInterrupted == false)
        #expect(snapAfterStop.sessionSnapshot.isOnline == false)
        #expect(snapAfterStop.sessionSnapshot.reconnectStatus == .idle)
        #expect(controller.frameSlot.readLatest() == nil)
        #expect(displayProbe.renderAndObserve().isCompletelyCleared == true)

        // 释放该会话停止前已排队的帧 A2，并再尝试经 sinkA 投递新帧 A3。
        let releasedQueued = try #require(commitGate.releaseOldestHeldFrame())
        #expect(releasedQueued.published == false)
        #expect(await controller.reconcileAfterManualCommitRelease(expectedSession: sinkA.boundSession) == false)
        #expect(displayProbe.renderAndObserve().isCompletelyCleared == true)

        let sampleA3AfterStop = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 3)
        #expect(await controller.deliverSample(sampleA3AfterStop, via: sinkA) == false)
        #expect(controller.currentSnapshot.lifecycleState.isStopped == true)
        #expect(controller.session.currentSnapshot.videoState.isStopped == true)
        #expect(displayProbe.renderAndObserve().isCompletelyCleared == true)
    }

    // MARK: - AC-06：无控制通道与通道未核实两种情况下，各阶段均保持仅投屏且分发层阻断触控与键盘输入（发送端计数恒为 0）

    @Test("AC-06：模拟无控制通道与控制通道未核实两种场景，贯穿连接、首帧、旋转、中断、恢复与停止逐阶段核对仅投屏及分发层零外发")
    func ac06_unverifiedAndMissingControlChannelsEnforceViewOnlyAndBlockTouchAndKeyboardAcrossAllStages() async throws {
        let candidateProfile = CoreDeviceIdentityProfile(
            verifiedIdentity: DeviceIdentityToken(verifiedIdentifier: "CANDIDATE-UDID-UNVERIFIED"),
            modelIdentifier: "iPhone15,4",
            displayName: "iPhone 15",
            developerModeEnabled: true,
            ddiMounted: true,
            indigoHIDAvailable: true,
            displayServiceAvailable: true
        )

        let scenarios: [(label: String, mode: IPhoneMirroringControlMode)] = [
            (
                "无控制通道",
                .noControlChannel(reason: "当前会话无控制通道，保持仅投屏")
            ),
            (
                "控制通道未核实（路线 A 双通道未通过同机核对）",
                .unverifiedControlChannel(
                    route: .routeAAirPlayPlusCoreDevice,
                    profile: candidateProfile,
                    reason: "AirPlay 与 CoreDevice 控制通道尚未核实同机，保持仅投屏"
                )
            ),
            (
                "控制通道未核实（路线 B 控制会话未核实身份）",
                .unverifiedControlChannel(
                    route: .routeBUnifiedCoreDevice,
                    profile: candidateProfile,
                    reason: "CoreDevice 控制通道尚未核实身份，保持仅投屏"
                )
            )
        ]

        for scenario in scenarios {
            let clock = ManualClock(initialNanoseconds: 20_000_000_000)
            // 显式挂载 isOpen == true 的模拟控制连接与已解锁态，防止因“连接未接线或锁屏态阻断”导致零输入假阳性通过！
            let mockSender = ReplayControlConnection(initiallyOpen: true, clock: clock)
            #expect(mockSender.isOpen == true)

            let (controller, displayProbe, _, record) = try makeMirroringHarness(
                controlMode: scenario.mode,
                initialConnection: mockSender,
                clock: clock,
                initialScreenLockState: .unlocked
            )

            let router = InputRouter(clock: clock)
            router.register(session: controller.session)
            router.selectDevice(record.id)
            let viewport = SurfaceViewport(boundsSize: SanitizedIPhoneMirroringFixture.verificationViewportSize)

            var cumulativeExpectedRejections: UInt64 = 0

            func assertViewOnlyAndBlockedAtDispatchLayer(stage: String, expectConnectionOpen: Bool = true) {
                let clientSnap = controller.currentSnapshot
                let sessionSnap = controller.session.currentSnapshot

                // 1. 核对当前阶段处于仅投屏状态，控制绝未被启用。
                #expect(clientSnap.isViewOnly == true, "[\(scenario.label) · \(stage)] 客户端必须保持仅投屏状态")
                #expect(clientSnap.controlMode.isControlVerified == false)
                #expect(sessionSnap.isEffectiveViewOnly == true, "[\(scenario.label) · \(stage)] 会话必须处于有效仅投屏状态")
                #expect(sessionSnap.canAcceptTouchControl == false)
                #expect(sessionSnap.controlState.isReady == false)
                #expect(!sessionSnap.capabilities.tap.isAvailable)
                #expect(!sessionSnap.capabilities.drag.isAvailable)
                #expect(!sessionSnap.capabilities.keyboard.isAvailable)
                #expect(!sessionSnap.capabilities.text.isAvailable)

                // 2. 从操作分发入口尝试触控（点按、拖动按下、长按、Home）与键盘输入（按键按下、按键抬起、文本提交）。
                let beforeRejected = controller.session.inputExecutor.metrics.rejectedCount
                let centerPoint = CGPoint(x: 455, y: 325)

                let tapRes = router.sendTap(to: record.id, viewPoint: centerPoint, viewport: viewport)
                let (gestureID, dragBeginRes) = router.beginGesture(on: record.id, viewPoint: centerPoint, viewport: viewport)
                let holdRes = router.sendAction(.hold(NormalizedPoint(u: 0.5, v: 0.5), durationMilliseconds: 500), to: record.id)
                let homeRes = router.sendAction(.home, to: record.id)
                let keyDownRes = router.sendAction(.keyDown(usage: 0x04), to: record.id)
                let keyUpRes = router.sendAction(.keyUp(usage: 0x04), to: record.id)
                let textRes = router.sendAction(.commitText(RedactedTextPayload("flyn-input")), to: record.id)

                #expect(gestureID == nil)
                for res in [tapRes, dragBeginRes, holdRes, homeRes, keyDownRes, keyUpRes, textRes] {
                    #expect(!res.wasDispatched, "[\(scenario.label) · \(stage)] 输入必须在分发层被阻断，实际：\(res)")
                }

                // 3. 核验全部 7 次输入确实到达了 DeviceInputExecutor 分发层并被其拒绝（排除 UI 未转发或未接线假通过）。
                cumulativeExpectedRejections += 7
                let metrics = controller.session.inputExecutor.metrics
                #expect(metrics.rejectedCount == beforeRejected + 7, "[\(scenario.label) · \(stage)] 操作必须到达分发执行器并计入拒绝计数")
                #expect(metrics.rejectedCount == cumulativeExpectedRejections)
                #expect(metrics.dispatchedCount == 0)

                // 4. 断言模拟控制连接状态符合当前阶段（运行期保持接线开启、停止后永久关闭）且收到输入数严格为 0。
                #expect(mockSender.isOpen == expectConnectionOpen)
                #expect(mockSender.committedRecords.isEmpty, "[\(scenario.label) · \(stage)] 模拟控制连接收到输入数必须为 0")
            }

            // 阶段 1：投屏连接（等待首帧）
            let sinkA = await controller.connect()
            assertViewOnlyAndBlockedAtDispatchLayer(stage: "投屏连接等待首帧")

            // 阶段 2：会话 A 首帧显示（此时画面已就绪，允许截图，但仍须严格阻断控制）
            let sampleA1 = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 1)
            #expect(await controller.deliverSample(sampleA1, via: sinkA) == true)
            #expect(displayProbe.renderAndObserve().detectedSession == .sessionA)
            #expect(controller.session.currentSnapshot.canCaptureScreenshot == true)
            assertViewOnlyAndBlockedAtDispatchLayer(stage: "会话 A 首帧显示")

            // 阶段 3：会话 A 横屏切换显示
            let sampleA2Landscape = try SanitizedIPhoneMirroringFixture.makeEncodedSample(
                sessionTag: .sessionA,
                frameSequence: 2,
                orientationEncoding: .unrotatedBuffer(rotationToDisplay: .landscape90)
            )
            #expect(await controller.deliverSample(sampleA2Landscape, via: sinkA) == true)
            #expect(displayProbe.renderAndObserve().hasValidUprightOrientationMarkers == true)
            assertViewOnlyAndBlockedAtDispatchLayer(stage: "会话 A 横屏显示")

            // 阶段 4：会话 A 中断清屏
            await controller.interrupt(reason: "模拟链路闪断")
            #expect(displayProbe.renderAndObserve().isCompletelyCleared == true)
            assertViewOnlyAndBlockedAtDispatchLayer(stage: "会话 A 中断清屏")

            // 阶段 5：中断恢复建立会话 B（等待 B 首帧）
            let sinkB = await controller.recover()
            assertViewOnlyAndBlockedAtDispatchLayer(stage: "恢复会话 B 等待首帧")

            // 阶段 6：恢复会话 B 首帧显示
            let sampleB1 = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionB, frameSequence: 1)
            #expect(await controller.deliverSample(sampleB1, via: sinkB) == true)
            #expect(displayProbe.renderAndObserve().detectedSession == .sessionB)
            assertViewOnlyAndBlockedAtDispatchLayer(stage: "恢复会话 B 首帧显示")

            // 阶段 7：主动停止投屏（控制连接同时被权威状态机永久关闭）
            await controller.stop(reason: "停止回放")
            #expect(displayProbe.renderAndObserve().isCompletelyCleared == true)
            assertViewOnlyAndBlockedAtDispatchLayer(stage: "主动停止投屏", expectConnectionOpen: false)
        }
    }

    // MARK: - AC-07：本次接入不新增依赖，不变更应用权限

    @Test("AC-07：工程配置、依赖清单与锁文件、内嵌产物及 Info.plist 权限声明较基线零新增依赖、零权限变更")
    func ac07_noNewDependenciesAndNoApplicationPermissionChanges() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AppleBridgeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // FlynKit
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // <repo>

        // 1. Package.swift 无外部依赖（零 .package(url:/path:) 声明、零 binaryTarget），无新增 Package.resolved 第三方锁文件。
        let packageManifestURL = repoRoot.appendingPathComponent("Packages/FlynKit/Package.swift")
        let packageManifest = try String(contentsOf: packageManifestURL, encoding: .utf8)
        #expect(!packageManifest.contains(".package("), "FlynKit 不得新增任何外部 Swift Package 依赖")
        #expect(!packageManifest.contains(".binaryTarget("), "FlynKit 不得引入第三方二进制目标")
        #expect(!FileManager.default.fileExists(atPath: repoRoot.appendingPathComponent("Packages/FlynKit/Package.resolved").path))
        #expect(!FileManager.default.fileExists(atPath: repoRoot.appendingPathComponent("Flyn.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved").path))

        // 2. project.yml 仅引用本地 Packages/FlynKit 四个既有模块，未启用签名团队、Hardened Runtime 或 entitlements。
        let projectYML = try String(contentsOf: repoRoot.appendingPathComponent("project.yml"), encoding: .utf8)
        #expect(projectYML.contains("DEVELOPMENT_TEAM: \"\""))
        #expect(projectYML.contains("ENABLE_HARDENED_RUNTIME: NO"))
        #expect(!projectYML.contains("CODE_SIGN_ENTITLEMENTS"))
        #expect(!projectYML.contains("entitlements:"))

        // 3. App/Flyn 与 Packages/FlynKit 下零 .entitlements 文件，零新增第三方可执行二进制。
        let fm = FileManager.default
        for subdir in ["App", "Packages/FlynKit/Sources"] {
            let dirURL = repoRoot.appendingPathComponent(subdir)
            if let enumerator = fm.enumerator(at: dirURL, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
                for case let fileURL as URL in enumerator {
                    let ext = fileURL.pathExtension.lowercased()
                    #expect(ext != "entitlements", "不得新增 entitlements 权限声明文件：\(fileURL.path)")
                    #expect(!["dylib", "so", "a", "xcframework", "framework", "jar"].contains(ext), "不得内嵌第三方二进制产物：\(fileURL.path)")
                }
            }
        }

        // 4. App/Flyn/Resources/Info.plist 严格保持原有 8 个基础 Bundle 元数据键，零新增隐私/本地网络/辅助功能/屏幕录制权限声明。
        let infoPlistURL = repoRoot.appendingPathComponent("App/Flyn/Resources/Info.plist")
        let plistData = try Data(contentsOf: infoPlistURL)
        let plistObj = try #require(
            try PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any]
        )
        let expectedKeys: Set<String> = [
            "CFBundleDevelopmentRegion",
            "CFBundleExecutable",
            "CFBundleIdentifier",
            "CFBundleInfoDictionaryVersion",
            "CFBundleName",
            "CFBundlePackageType",
            "CFBundleShortVersionString",
            "CFBundleVersion"
        ]
        #expect(Set(plistObj.keys) == expectedKeys, "Info.plist 不得新增或变更任何应用权限键，当前键集合：\(plistObj.keys.sorted())")
    }

    // MARK: - 补充反例回归：纯异步 enqueue 投递自动同步会话元数据，且源端排队缓冲在停止/中断后冲刷零串帧

    @Test("反例复核：纯异步 enqueue 通道自动同步 DeviceSession 元数据，模拟源端排队队列在停止后继续冲刷不更新画面")
    func counterexample_asyncEnqueueSyncsDeviceSessionAndDrainingSourceBufferAfterStopRemainsCleared() async throws {
        let (controller, displayProbe, _, _) = try makeMirroringHarness()
        let sinkA = await controller.connect()

        let sampleA1 = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 1)
        let sampleA2 = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 2)
        let sampleA3 = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 3)

        // 模拟源端发送队列：先异步送出 A1，暂扣 A2、A3 在源端排队缓冲。
        var simulatedSourcePendingQueue: [IPhoneMirroringEncodedSample] = [sampleA2, sampleA3]
        #expect(sinkA.enqueue(sampleA1) == true)

        for _ in 0..<40 {
            if controller.session.currentSnapshot.latestFrame?.frameID == 1 {
                break
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(controller.session.currentSnapshot.videoState == .ready)
        #expect(controller.session.currentSnapshot.latestFrame?.frameID == 1)
        #expect(controller.session.currentSnapshot.timingMetrics.generatedFrameCount == 1)
        #expect(displayProbe.renderAndObserve().detectedFrameSequence == 1)

        // 主动停止后冲刷源端尚未发完的排队帧 A2、A3：全部在接收入口被阻断，会话持续处于 stopped，画面持续为空。
        await controller.stop(reason: "停止投屏并冲刷源端残余队列")
        #expect(displayProbe.renderAndObserve().isCompletelyCleared == true)

        while !simulatedSourcePendingQueue.isEmpty {
            let queued = simulatedSourcePendingQueue.removeFirst()
            #expect(sinkA.enqueue(queued) == false)
            #expect(displayProbe.renderAndObserve().isCompletelyCleared == true)
        }
        #expect(controller.currentSnapshot.lifecycleState.isStopped == true)
        #expect(controller.session.currentSnapshot.videoState.isStopped == true)
        #expect(controller.session.currentSnapshot.latestFrame == nil)
    }

    // MARK: - F-009 回归（AC-02）：DesktopWindowManager 原生无边框窗口初始尺寸与同一会话横竖屏切换宽高比同步

    @Test("AC-02 / F-009：接入的 iPhone 投屏窗口纳入 DesktopWindowManager 布局与回退尺寸计算，同一会话横竖屏切换同步窗口宽高比")
    @MainActor
    func ac02_desktopWindowManagerSynchronizesAttachedMirroringWindowAspectRatioAcrossOrientationSwitches() async throws {
        let screenRect = CGRect(x: 0, y: 0, width: 1512, height: 894)
        let portraitAspect = 360.0 / 780.0   // 6:13 ≈ 0.461538
        let landscapeAspect = 780.0 / 360.0  // 13:6 ≈ 2.166667

        func measuredWindowVideoAspect(_ window: NSWindow) -> Double {
            let videoHeight = max(1.0, window.frame.height - DesktopWindowLayoutEngine.bottomDragStripHeight)
            return Double(window.frame.width / videoHeight)
        }

        // 1. 验证 ensureDeviceWindowCreated 在初始布局与回退路径（如初始关窗或自定义横屏 nativeSize）均按真实宽高比计算尺寸，绝不硬编码 332×740。
        do {
            let workspace = WorkspaceViewModel()
            let manager = DesktopWindowManager(
                viewModel: workspace,
                contentBuilders: .headlessPlaceholder,
                presentsWindowsOnScreen: false,
                screenVisibleRectOverride: screenRect,
                animationsEnabledOverride: false
            )
            defer {
                manager.shutdown()
                workspace.shutdownOfflineProducers()
            }

            let landscapeFallbackRecord = DeviceRecord(platform: .iOS, displayName: "横屏初始投屏", transport: .airPlay)
            let landscapeMirror = IPhoneMirroringSessionController(record: landscapeFallbackRecord)
            _ = await landscapeMirror.connect()

            // 先关闭该设备窗使 initialLayout.deviceWindows 不包含它，再触发 launchWorkspace 验证 ensureDeviceWindowCreated 的回退分支。
            workspace.handleDeviceWindowClosed(landscapeFallbackRecord.id)
            await workspace.coordinator.drainPendingEvents()
            workspace.attachIPhoneMirroringSession(
                landscapeMirror,
                nativeSize: SanitizedIPhoneMirroringFixture.landscapeSourceSize
            )
            manager.launchWorkspace()

            let createdFallbackWin = try #require(manager.deviceWindows[landscapeFallbackRecord.id])
            #expect(createdFallbackWin.isVisible == false, "离线测试严禁弹出真实桌面窗口或抢占焦点")
            #expect(createdFallbackWin.frame.size != CGSize(width: 332, height: 740))
            #expect(abs(measuredWindowVideoAspect(createdFallbackWin) - landscapeAspect) < 0.02)
        }

        // 2. 验证同一会话内连续回放 竖屏 -> 横屏 -> 竖屏（覆盖未旋转缓冲 + 方向角与预旋转缓冲两种路径，以及手动拖窗后横竖屏切换），
        //    DesktopWindowManager 托管的原生无边框设备窗口均自动同步源画面宽高比。
        let encodingPaths: [(label: String, encodings: [IPhoneMirroringFrameOrientationEncoding])] = [
            (
                "未旋转缓冲 + 旋转元数据",
                [
                    .unrotatedBuffer(rotationToDisplay: .portrait0),
                    .unrotatedBuffer(rotationToDisplay: .landscape90),
                    .unrotatedBuffer(rotationToDisplay: .portrait0)
                ]
            ),
            (
                "预旋转像素缓冲",
                [
                    .preRotatedBuffer(visualOrientation: .portrait0),
                    .preRotatedBuffer(visualOrientation: .landscape90),
                    .preRotatedBuffer(visualOrientation: .portrait0)
                ]
            )
        ]

        for path in encodingPaths {
            let workspace = WorkspaceViewModel()
            let manager = DesktopWindowManager(
                viewModel: workspace,
                contentBuilders: .headlessPlaceholder,
                presentsWindowsOnScreen: false,
                screenVisibleRectOverride: screenRect,
                animationsEnabledOverride: false
            )
            defer {
                manager.shutdown()
                workspace.shutdownOfflineProducers()
            }

            manager.launchWorkspace()
            #expect(manager.consoleWindow?.isVisible == false)

            let record = DeviceRecord(platform: .iOS, displayName: "模拟 iPhone (\(path.label))", transport: .airPlay)
            let mirror = IPhoneMirroringSessionController(record: record)
            let sink = await mirror.connect()
            workspace.attachIPhoneMirroringSession(mirror)

            let mirrorWindow = try #require(manager.deviceWindows[record.id])
            #expect(mirrorWindow.isVisible == false)
            // 首帧前按回退 nativeSize (590×1278) + portrait0 纳入桌面平铺布局。
            let initialNativeAspect = 590.0 / 1278.0
            #expect(abs(measuredWindowVideoAspect(mirrorWindow) - initialNativeAspect) < 0.015)

            let expectedAspects = [portraitAspect, landscapeAspect, portraitAspect]
            for (index, encoding) in path.encodings.enumerated() {
                let seq = UInt64(index + 1)
                let sample = try SanitizedIPhoneMirroringFixture.makeEncodedSample(
                    sessionTag: .sessionA,
                    frameSequence: seq,
                    orientationEncoding: encoding
                )
                #expect(await mirror.deliverSample(sample, via: sink) == true)

                // 等待 DeviceSession 快照流在 MainActor 驱动 WorkspaceViewModel -> DesktopWindowManager.syncWindowsAndLayout。
                let targetAspect = expectedAspects[index]
                for _ in 0..<30 {
                    if abs(measuredWindowVideoAspect(mirrorWindow) - targetAspect) < 0.015 {
                        break
                    }
                    await Task.yield()
                    try? await Task.sleep(for: .milliseconds(10))
                }

                let liveAspect = measuredWindowVideoAspect(mirrorWindow)
                #expect(
                    abs(liveAspect - targetAspect) < 0.015,
                    "[\(path.label) · 段 #\(seq)] 设备窗口显示区宽高比 \(liveAspect) 必须同步匹配源画面宽高比 \(targetAspect)"
                )

                // 校验 windowWillResize 手动缩放锁定的宽高比与当前方向实时一致。
                let lockedSize = manager.windowWillResize(mirrorWindow, to: NSSize(width: 420, height: 420))
                let lockedVideoAspect = Double(lockedSize.width / max(1.0, lockedSize.height - DesktopWindowLayoutEngine.bottomDragStripHeight))
                #expect(abs(lockedVideoAspect - targetAspect) < 0.015)

                // 在首段竖屏完成后模拟一次用户手动拖窗，验证下一段切入横屏时不会卡在旧竖屏手动外框。
                if index == 0 {
                    let currentTopLeft = DesktopWindowLayoutEngine.fromAppKitScreenFrame(mirrorWindow.frame, in: screenRect)
                    let draggedTopLeft = currentTopLeft.offsetBy(dx: 36, dy: 18)
                    workspace.notifyWindowMoved(deviceID: record.id, manualFrame: draggedTopLeft)
                    await workspace.coordinator.drainPendingEvents()
                }
            }
        }
    }

    // MARK: - F-028 回归（AC-05 / AC-03 / AC-04）：A2 已提交给 Metal 但尚未上屏时停止或中断，核对主线程遮挡与不重绘可见输出

    @Test("AC-05 & AC-03 / F-028：A2 已调用 present/commit 但尚未上屏时停止或中断，主线程同步遮挡旧显示层，A2 迟到上屏不露画面，确认清屏或新代次 B1 上屏后才按代次解除遮挡")
    @MainActor
    func ac05_ac03_inFlightCommittedMetalDrawableCannotUpdateVisibleOutputAfterStopOrInterrupt() async throws {
        // 阶段 1（AC-05）：A1 已上屏，A2 已提交给 Metal 并释放 renderCommitLock、尚未完成上屏时主动停止投屏。
        do {
            let record = DeviceRecord(
                platform: .iOS,
                verifiedIdentity: DeviceIdentityToken(verifiedIdentifier: "SIM-IPHONE-F028-STOP"),
                displayName: "模拟 iPhone 15 (Stop)",
                transport: .airPlay
            )
            let clock = ManualClock(initialNanoseconds: 30_000_000_000)
            let controller = IPhoneMirroringSessionController(record: record, clock: clock)
            let bindingKey = SurfaceBindingKey(
                windowID: WorkspaceWindowID.device(record.id).rawValue,
                surfaceID: UUID(),
                bindingGeneration: 1,
                deviceID: record.id
            )
            controller.session.bindSurfaceSynchronously(bindingKey)

            let surfaceProbe = try ControllablePresentableDisplayProbe(
                frameSlot: controller.frameSlot,
                bindingKey: bindingKey,
                clock: clock
            ) { [controller] receipt in
                Task { _ = await controller.recordPresentation(receipt) }
            }
            defer { surfaceProbe.teardown() }
            controller.attachRenderer(surfaceProbe.renderer)

            let sinkA = await controller.connect()

            // 1. A1 解码、提交并完成上屏：不重绘直接观测可见输出应为 A1（帧 #1）。
            let sampleA1 = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 1)
            #expect(await controller.deliverSample(sampleA1, via: sinkA) == true)
            clock.advance(nanoseconds: 5_000_000)
            #expect(surfaceProbe.submitDrawAndWaitGPUCommit() == true)
            #expect(surfaceProbe.pendingPresentationCount == 1)
            surfaceProbe.completeOldestPendingPresentation(presentedTime: 1.0)

            let visibleA1 = surfaceProbe.observeVisibleOutputWithoutRedraw()
            #expect(visibleA1.isCompletelyCleared == false)
            #expect(visibleA1.detectedSession == .sessionA)
            #expect(visibleA1.detectedFrameSequence == 1)
            #expect(surfaceProbe.renderer.isDisplayOccluded == false)
            #expect(surfaceProbe.isMainThreadOcclusionShieldVisible == false)
            let receiptsAfterA1 = surfaceProbe.recordedReceipts.count
            #expect(receiptsAfterA1 == 1)

            // 2. A2 解码并调用 submitDisplayDraw（内部完成 present + commit 并释放 renderCommitLock，GPU 已画入 A2 drawable，但尚未上屏）。
            let sampleA2 = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 2)
            #expect(await controller.deliverSample(sampleA2, via: sinkA) == true)
            clock.advance(nanoseconds: 5_000_000)
            #expect(surfaceProbe.submitDrawAndWaitGPUCommit() == true)
            #expect(surfaceProbe.pendingPresentationCount == 1)

            // 3. 在 A2 尚未上屏前主动停止投屏：不触发任何重绘，立即核对可见输出已被主线程清屏遮挡层同步清空。
            await controller.stop(reason: "A2 已提交给 Metal 尚未上屏时主动停止")
            #expect(controller.currentSnapshot.lifecycleState.isStopped == true)
            #expect(surfaceProbe.renderer.displayedSnapshot == nil)
            #expect(surfaceProbe.renderer.isDisplayOccluded == true)
            #expect(surfaceProbe.isMainThreadOcclusionShieldVisible == true)
            #expect(surfaceProbe.observeVisibleOutputWithoutRedraw().isCompletelyCleared == true)

            // 4. 让在途的 A2 在 stop() 返回后完成上屏并触发 addPresentedHandler（全程严禁主动重绘！）：
            //    底层 drawable 虽已翻转为 A2 纹理，但主线程遮挡层不得解除、回执不得上报，用户可见输出必须持续为空！
            surfaceProbe.completeOldestPendingPresentation(presentedTime: 2.0)
            #expect(surfaceProbe.pendingPresentationCount == 0)
            let underlyingAfterA2Swap = surfaceProbe.inspectUnderlyingFrontDrawableIgnoringShield()
            #expect(underlyingAfterA2Swap.detectedSession == .sessionA && underlyingAfterA2Swap.detectedFrameSequence == 2)

            let visibleAfterA2Presented = surfaceProbe.observeVisibleOutputWithoutRedraw()
            #expect(visibleAfterA2Presented.isCompletelyCleared == true, "停止后迟到完成上屏的 A2 严禁露出可见画面")
            #expect(visibleAfterA2Presented.detectedSession == nil)
            #expect(visibleAfterA2Presented.detectedFrameSequence == nil)
            #expect(surfaceProbe.renderer.isDisplayOccluded == true)
            #expect(surfaceProbe.isMainThreadOcclusionShieldVisible == true)
            #expect(surfaceProbe.recordedReceipts.count == receiptsAfterA1)
            #expect(controller.session.currentSnapshot.activePresentation == nil)

            // 5. 后续清屏绘制：未确认上屏（presentedTime <= 0）时不得提前解除遮挡；仅在清屏帧确认上屏（presentedTime > 0）后解除遮挡且可见输出保持全空。
            #expect(surfaceProbe.submitDrawAndWaitGPUCommit() == true)
            surfaceProbe.completeOldestPendingPresentation(presentedTime: 0.0)
            #expect(surfaceProbe.renderer.isDisplayOccluded == true)
            #expect(surfaceProbe.isMainThreadOcclusionShieldVisible == true)
            #expect(surfaceProbe.observeVisibleOutputWithoutRedraw().isCompletelyCleared == true)

            #expect(surfaceProbe.submitDrawAndWaitGPUCommit() == true)
            surfaceProbe.completeOldestPendingPresentation(presentedTime: 3.0)
            #expect(surfaceProbe.renderer.isDisplayOccluded == false)
            #expect(surfaceProbe.isMainThreadOcclusionShieldVisible == false)
            #expect(surfaceProbe.observeVisibleOutputWithoutRedraw().isCompletelyCleared == true)
        }

        // 阶段 2（AC-03 & AC-04）：A1 已上屏，A2 已提交尚未上屏时中断，A2 迟到上屏保持全空；恢复会话 B 后仅在 B1 确认上屏时解除遮挡，延迟 A 清屏不误遮 B1。
        do {
            let record = DeviceRecord(
                platform: .iOS,
                verifiedIdentity: DeviceIdentityToken(verifiedIdentifier: "SIM-IPHONE-F028-INTERRUPT"),
                displayName: "模拟 iPhone 15 (Interrupt)",
                transport: .airPlay
            )
            let clock = ManualClock(initialNanoseconds: 40_000_000_000)
            let controller = IPhoneMirroringSessionController(record: record, clock: clock)
            let bindingKey = SurfaceBindingKey(
                windowID: WorkspaceWindowID.device(record.id).rawValue,
                surfaceID: UUID(),
                bindingGeneration: 1,
                deviceID: record.id
            )
            controller.session.bindSurfaceSynchronously(bindingKey)

            let surfaceProbe = try ControllablePresentableDisplayProbe(
                frameSlot: controller.frameSlot,
                bindingKey: bindingKey,
                clock: clock
            )
            defer { surfaceProbe.teardown() }
            controller.attachRenderer(surfaceProbe.renderer)

            let sinkA = await controller.connect()
            let sampleA1 = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 1)
            #expect(await controller.deliverSample(sampleA1, via: sinkA) == true)
            clock.advance(nanoseconds: 5_000_000)
            #expect(surfaceProbe.submitDrawAndWaitGPUCommit() == true)
            surfaceProbe.completeOldestPendingPresentation(presentedTime: 1.0)
            #expect(surfaceProbe.observeVisibleOutputWithoutRedraw().detectedFrameSequence == 1)

            // 提交 A2 到 Metal 但暂不上屏，随后触发会话中断。
            let sampleA2 = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionA, frameSequence: 2)
            #expect(await controller.deliverSample(sampleA2, via: sinkA) == true)
            clock.advance(nanoseconds: 5_000_000)
            #expect(surfaceProbe.submitDrawAndWaitGPUCommit() == true)
            #expect(surfaceProbe.pendingPresentationCount == 1)

            await controller.interrupt(reason: "A2 在途未上屏时模拟中断")
            #expect(controller.currentSnapshot.lifecycleState.isInterrupted == true)
            #expect(surfaceProbe.renderer.isDisplayOccluded == true)
            #expect(surfaceProbe.isMainThreadOcclusionShieldVisible == true)
            #expect(surfaceProbe.observeVisibleOutputWithoutRedraw().isCompletelyCleared == true)

            // 建立恢复会话 B，随后旧会话 A 的在途 drawable A2 才在底层完成上屏：严禁解除遮挡或闪现 A2。
            let sinkB = await controller.recover()
            #expect(sinkB.boundSession.generation > sinkA.boundSession.generation)
            surfaceProbe.completeOldestPendingPresentation(presentedTime: 2.0)
            #expect(surfaceProbe.inspectUnderlyingFrontDrawableIgnoringShield().detectedSession == .sessionA)
            #expect(surfaceProbe.renderer.isDisplayOccluded == true)
            #expect(surfaceProbe.isMainThreadOcclusionShieldVisible == true)
            #expect(surfaceProbe.observeVisibleOutputWithoutRedraw().isCompletelyCleared == true)

            // 会话 B 首帧 B1 提交给 Metal 但尚未确认上屏期间（且穿插旧会话 A 的延迟作用域清屏），遮挡持续保持，不提前暴露底层旧帧 A2。
            let sampleB1 = try SanitizedIPhoneMirroringFixture.makeEncodedSample(sessionTag: .sessionB, frameSequence: 1)
            #expect(await controller.deliverSample(sampleB1, via: sinkB) == true)
            clock.advance(nanoseconds: 5_000_000)
            #expect(surfaceProbe.submitDrawAndWaitGPUCommit() == true)
            #expect(surfaceProbe.renderer.isDisplayOccluded == true)
            #expect(surfaceProbe.observeVisibleOutputWithoutRedraw().isCompletelyCleared == true)

            await controller.performScopedClear(throughGeneration: sinkA.boundSession.generation)
            #expect(surfaceProbe.renderer.isDisplayOccluded == true)

            // B1 确认上屏（presentedTime > 0）：按代次解除主线程遮挡层，不重绘直接观测可见输出即为 B1；后续延迟 A 清屏绝不误遮 B1。
            surfaceProbe.completeOldestPendingPresentation(presentedTime: 3.0)
            #expect(surfaceProbe.renderer.isDisplayOccluded == false)
            #expect(surfaceProbe.isMainThreadOcclusionShieldVisible == false)
            let visibleB1 = surfaceProbe.observeVisibleOutputWithoutRedraw()
            #expect(visibleB1.isCompletelyCleared == false)
            #expect(visibleB1.hasValidUprightOrientationMarkers == true)
            #expect(visibleB1.detectedSession == .sessionB)
            #expect(visibleB1.detectedFrameSequence == 1)

            await controller.performScopedClear(throughGeneration: sinkA.boundSession.generation)
            #expect(surfaceProbe.renderer.isDisplayOccluded == false)
            #expect(surfaceProbe.isMainThreadOcclusionShieldVisible == false)
            #expect(surfaceProbe.observeVisibleOutputWithoutRedraw().detectedSession == .sessionB)
        }
    }

    @Test("PR #36 P2-2 离屏回归：LocalReplayProducer 恢复换连后从新 ReplayControlConnection 读取点击、色相与回显")
    @MainActor
    func localReplayProducerSwapsControlConnectionOnRecoveryAndRendersNewTapEchoes() async throws {
        let clock = ManualClock(initialNanoseconds: 50_000_000_000)
        let controller = OfflineWorkspaceController(
            runtimeMode: .offlineDemo,
            sideEffectGateway: OfflineZeroSideEffectGateway(),
            clock: clock
        )
        await controller.bootstrapSessions(produceInitialMetadata: true)
        let devB = controller.deviceB
        let oldConn = devB.controlConnection
        let surfaceB = UUID()
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 400, height: 640))
        let bindingB = await controller.bindSurface(
            windowID: .main,
            surfaceID: surfaceB,
            bindingGeneration: 1,
            deviceID: devB.id
        )

        let slot = LatestFrameSlot(deviceID: devB.id)
        let producer = LocalReplayProducer(
            deviceID: devB.id,
            title: devB.displayName,
            subtitle: devB.subtitle,
            watermarkID: devB.watermarkID,
            sourceSize: PixelSize(width: 320, height: 640),
            orientation: .portrait0,
            isViewOnly: false,
            initialSession: devB.session.currentSnapshot.session,
            frameSlot: slot,
            controlConnection: oldConn,
            clock: clock
        )
        defer { producer.stop() }

        // 负对照：故意保留旧连接的 LocalReplayProducer（用于排除时钟/帧序号动画带来的全帧差异假阳性）。
        let staleSlot = LatestFrameSlot(deviceID: devB.id)
        let staleProducer = LocalReplayProducer(
            deviceID: devB.id,
            title: devB.displayName,
            subtitle: devB.subtitle,
            watermarkID: devB.watermarkID,
            sourceSize: PixelSize(width: 320, height: 640),
            orientation: .portrait0,
            isViewOnly: false,
            initialSession: devB.session.currentSnapshot.session,
            frameSlot: staleSlot,
            controlConnection: oldConn,
            clock: clock
        )
        defer { staleProducer.stop() }

        func readPixelDigest(_ pb: CVPixelBuffer) -> Data {
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            let height = CVPixelBufferGetHeight(pb)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            guard let base = CVPixelBufferGetBaseAddress(pb) else { return Data() }
            return Data(bytes: base, count: height * bpr)
        }

        func countDifferingPixels(
            _ lhs: CVPixelBuffer,
            _ rhs: CVPixelBuffer,
            xRange: Range<Int>,
            yRange: Range<Int>
        ) -> Int {
            CVPixelBufferLockBaseAddress(lhs, .readOnly)
            CVPixelBufferLockBaseAddress(rhs, .readOnly)
            defer {
                CVPixelBufferUnlockBaseAddress(rhs, .readOnly)
                CVPixelBufferUnlockBaseAddress(lhs, .readOnly)
            }
            guard let p1 = CVPixelBufferGetBaseAddress(lhs)?.assumingMemoryBound(to: UInt8.self),
                  let p2 = CVPixelBufferGetBaseAddress(rhs)?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            let bpr1 = CVPixelBufferGetBytesPerRow(lhs)
            let bpr2 = CVPixelBufferGetBytesPerRow(rhs)
            var diff = 0
            for y in yRange {
                let row1 = p1.advanced(by: y * bpr1)
                let row2 = p2.advanced(by: y * bpr2)
                for x in xRange {
                    let off = x * 4
                    if row1[off] != row2[off]
                        || row1[off + 1] != row2[off + 1]
                        || row1[off + 2] != row2[off + 2]
                        || row1[off + 3] != row2[off + 3] {
                        diff += 1
                    }
                }
            }
            return diff
        }

        // 1. 呈现首帧、选中 B 并拖动中途掉线（关闭受污染旧连接）。
        let initialFrame = try #require(devB.session.currentSnapshot.latestFrame)
        clock.advance(seconds: 0.005)
        #expect(await controller.receivePresentationReceipt(PresentationReceipt(
            binding: bindingB,
            session: initialFrame.session,
            frameID: initialFrame.frameID,
            geometryID: initialFrame.geometryID,
            generatedAtNanoseconds: initialFrame.receivedAtNanoseconds,
            presentedAtNanoseconds: clock.nowNanoseconds()
        )))
        let center = CGPoint(x: 200, y: 320)
        await controller.activateWindow(.main)
        _ = await controller.pointerDown(in: .main, surfaceID: surfaceB, deviceID: devB.id, viewPoint: center, viewport: viewport)
        _ = controller.pointerUp(in: .main, surfaceID: surfaceB, deviceID: devB.id, viewPoint: center, viewport: viewport)
        _ = await controller.pointerDown(in: .main, surfaceID: surfaceB, deviceID: devB.id, viewPoint: center, viewport: viewport)
        _ = controller.pointerDragged(in: .main, surfaceID: surfaceB, deviceID: devB.id, viewPoint: CGPoint(x: 215, y: 340), viewport: viewport)
        await controller.simulateDisconnect(deviceID: devB.id)
        #expect(oldConn.isOpen == false)

        // 2. 恢复并更换新控制连接，仅更新生产 producer（负对照 staleProducer 保持旧连接），同帧号生产点击前基线帧。
        let recoveredFrame = try #require(await controller.simulateRecover(deviceID: devB.id, produceMetadataFrame: true))
        let newConn = controller.deviceB.controlConnection
        #expect(newConn.connectionID != oldConn.connectionID)
        clock.advance(seconds: 0.005)
        #expect(await controller.receivePresentationReceipt(PresentationReceipt(
            binding: bindingB,
            session: recoveredFrame.session,
            frameID: recoveredFrame.frameID,
            geometryID: recoveredFrame.geometryID,
            generatedAtNanoseconds: recoveredFrame.receivedAtNanoseconds,
            presentedAtNanoseconds: clock.nowNanoseconds()
        )))
        producer.update(
            session: recoveredFrame.session,
            isFrozenDisconnected: false,
            geometryID: recoveredFrame.geometryID,
            controlConnection: newConn,
            renderImmediately: true
        )
        staleProducer.update(
            session: recoveredFrame.session,
            isFrozenDisconnected: false,
            geometryID: recoveredFrame.geometryID,
            renderImmediately: true
        )
        for _ in 0..<40 {
            if slot.readLatest()?.snapshot.session == recoveredFrame.session
                && staleSlot.readLatest()?.snapshot.session == recoveredFrame.session { break }
            try? await Task.sleep(for: .milliseconds(15))
        }
        let beforeTapFrame = try #require(slot.readLatest())
        let beforeStaleFrame = try #require(staleSlot.readLatest())
        #expect(beforeTapFrame.snapshot.frameID == beforeStaleFrame.snapshot.frameID)

        // 3. 在新连接上执行点按（旧连接 0 新增，新连接写入回显并推进 activeColorIndex），
        //    同帧号对比：仅更新后的 producer 在点击中心区与回显标签区发生显著像素变化，负对照旧连接在点击中心区严格为 0 像素变化。
        _ = await controller.pointerDown(in: .main, surfaceID: surfaceB, deviceID: devB.id, viewPoint: center, viewport: viewport)
        _ = controller.pointerUp(in: .main, surfaceID: surfaceB, deviceID: devB.id, viewPoint: center, viewport: viewport)
        _ = await controller.pointerDown(in: .main, surfaceID: surfaceB, deviceID: devB.id, viewPoint: center, viewport: viewport)
        _ = controller.pointerUp(in: .main, surfaceID: surfaceB, deviceID: devB.id, viewPoint: center, viewport: viewport)
        #expect(newConn.committedRecords.count == 1)
        #expect(newConn.recentEchoes.count == 1)
        #expect(newConn.activeColorIndex == 1)

        let targetFrameID = beforeTapFrame.snapshot.frameID + 1
        producer.triggerImmediateRefresh()
        staleProducer.triggerImmediateRefresh()
        for _ in 0..<40 {
            if (slot.readLatest()?.snapshot.frameID ?? 0) >= targetFrameID
                && (staleSlot.readLatest()?.snapshot.frameID ?? 0) >= targetFrameID { break }
            try? await Task.sleep(for: .milliseconds(15))
        }
        let afterTapFrame = try #require(slot.readLatest())
        let afterStaleFrame = try #require(staleSlot.readLatest())
        #expect(afterTapFrame.snapshot.frameID == afterStaleFrame.snapshot.frameID)

        // 点击中心区域（320×640 中央 120×120 框）：负对照旧连接严格 0 像素变化，换连后 producer 必须有显著回显绘制变化。
        let tapCenterDiffUpdated = countDifferingPixels(
            beforeTapFrame.pixelBuffer,
            afterTapFrame.pixelBuffer,
            xRange: 100..<220,
            yRange: 260..<380
        )
        let tapCenterDiffStale = countDifferingPixels(
            beforeStaleFrame.pixelBuffer,
            afterStaleFrame.pixelBuffer,
            xRange: 100..<220,
            yRange: 260..<380
        )
        let sameFrameUpdatedVsStaleFullDiff = countDifferingPixels(
            afterTapFrame.pixelBuffer,
            afterStaleFrame.pixelBuffer,
            xRange: 0..<320,
            yRange: 0..<640
        )
        #expect(tapCenterDiffStale == 0, "负对照旧连接在点击中心区应为 0 像素变化，实际 \(tapCenterDiffStale)")
        #expect(tapCenterDiffUpdated >= 200, "换连后点击中心区应绘制触控回显，实际仅变化 \(tapCenterDiffUpdated) 像素")
        #expect(sameFrameUpdatedVsStaleFullDiff >= 1000, "同帧号下新连接与旧连接整帧差异应包含回显与色相变化，实际 \(sameFrameUpdatedVsStaleFullDiff) 像素")
        #expect(readPixelDigest(afterTapFrame.pixelBuffer) != readPixelDigest(afterStaleFrame.pixelBuffer))
    }
}

/// 可控在途上屏探针：绑定离屏 `MTKView`（零桌面弹窗、零焦点抢占）并走生产 `MetalVideoRenderer.submitDisplayDraw` 路径，
/// 支持将某帧精确停留在“已完成 `present` + `commit` 并释放 `renderCommitLock`，但尚未上屏触发 `addPresentedHandler`”的在途窗口，
/// 并直接按真实主线程遮挡层 + 已上屏前缓冲纹理合成核对可见输出，绝不靠主动重绘掩盖在途帧泄漏。
@MainActor
private final class ControllablePresentableDisplayProbe {
    private final class PendingTextureDrawable: MetalPresentableDrawable, @unchecked Sendable {
        private struct State: @unchecked Sendable {
            var handlers: [@Sendable (CFTimeInterval) -> Void] = []
            var commandBuffer: MTLCommandBuffer?
        }

        let texture: MTLTexture
        private let lock = OSAllocatedUnfairLock(initialState: State())

        init(texture: MTLTexture) {
            self.texture = texture
        }

        func addPresentedHandler(_ handler: @escaping @Sendable (CFTimeInterval) -> Void) {
            lock.withLockUnchecked { $0.handlers.append(handler) }
        }

        func encodePresent(on commandBuffer: MTLCommandBuffer) {
            lock.withLockUnchecked { $0.commandBuffer = commandBuffer }
        }

        func waitUntilGPUCompleted() {
            let cb = lock.withLockUnchecked { $0.commandBuffer }
            cb?.waitUntilCompleted()
        }

        func firePresentedHandlers(presentedTime: CFTimeInterval) {
            let handlers = lock.withLockUnchecked { state -> [@Sendable (CFTimeInterval) -> Void] in
                let copy = state.handlers
                state.handlers.removeAll()
                return copy
            }
            for handler in handlers {
                handler(presentedTime)
            }
        }
    }

    let mtlDevice: MTLDevice
    let mtkView: MTKView
    let renderer: MetalVideoRenderer
    let viewportSize: CGSize

    private var pendingDrawables: [PendingTextureDrawable] = []
    private var frontPresentedTexture: MTLTexture?
    private let receiptsLock = OSAllocatedUnfairLock<[PresentationReceipt]>(initialState: [])

    init(
        frameSlot: LatestFrameSlot,
        bindingKey: SurfaceBindingKey,
        clock: any MonotonicClock,
        viewportSize: CGSize = SanitizedIPhoneMirroringFixture.verificationViewportSize,
        onPresented: (@Sendable (PresentationReceipt) -> Void)? = nil
    ) throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "当前主机缺少可用 Metal 设备")
        self.mtlDevice = device
        self.viewportSize = viewportSize
        self.mtkView = MTKView(frame: CGRect(origin: .zero, size: viewportSize), device: device)
        self.mtkView.isPaused = true
        self.mtkView.enableSetNeedsDisplay = false

        let receiptsBox = self.receiptsLock
        self.renderer = try MetalVideoRenderer(
            device: device,
            frameSlot: frameSlot,
            bindingKey: bindingKey,
            clock: clock,
            onPresented: { receipt in
                receiptsBox.withLock { $0.append(receipt) }
                onPresented?(receipt)
            }
        )
        self.renderer.attachDisplayView(self.mtkView)
    }

    var recordedReceipts: [PresentationReceipt] {
        receiptsLock.withLock { $0 }
    }

    var pendingPresentationCount: Int {
        pendingDrawables.count
    }

    var isMainThreadOcclusionShieldVisible: Bool {
        guard let hostLayer = mtkView.layer,
              let shield = hostLayer.sublayers?.first(where: { $0.name == "com.flyn.metal.occlusionShield" }) else {
            return false
        }
        return !shield.isHidden && shield.opacity >= 0.99 && shield.bounds.size == hostLayer.bounds.size
    }

    /// 调用与 `MTKView.draw(in:)` 完全同源的 `submitDisplayDraw` 提交一次 GPU 渲染，但将上屏交换暂扣在在途队列中。
    @discardableResult
    func submitDrawAndWaitGPUCommit() -> Bool {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: Int(viewportSize.width),
            height: Int(viewportSize.height),
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        guard let tex = mtlDevice.makeTexture(descriptor: desc) else {
            return false
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = tex

        let drawable = PendingTextureDrawable(texture: tex)
        let committed = renderer.submitDisplayDraw(
            presentable: drawable,
            renderPassDescriptor: pass,
            viewportSize: viewportSize
        )
        guard committed else {
            return false
        }
        drawable.waitUntilGPUCompleted()
        pendingDrawables.append(drawable)
        return true
    }

    /// 完成最早一条在途 drawable 的屏幕交换并触发其 `addPresentedHandler`。
    func completeOldestPendingPresentation(presentedTime: CFTimeInterval) {
        guard !pendingDrawables.isEmpty else { return }
        let drawable = pendingDrawables.removeFirst()
        frontPresentedTexture = drawable.texture
        drawable.firePresentedHandlers(presentedTime: presentedTime)
        renderer.syncDisplayIsolationOnMainThread()
    }

    /// 不触发任何重绘，直接合成观测当前用户可见输出（若主线程不透明遮挡层覆盖在 `MTKView` 之上，可见画面为遮挡层清屏背景；否则为当前前缓冲纹理）。
    func observeVisibleOutputWithoutRedraw() -> NativeRenderedObservation {
        if isMainThreadOcclusionShieldVisible {
            return Self.clearedObservation()
        }
        guard let frontPresentedTexture else {
            return Self.clearedObservation()
        }
        return OffscreenNativeMetalDisplayProbe.inspectTexture(frontPresentedTexture)
    }

    /// 绕过遮挡层直接检查底层最后一次完成交换的 drawable 纹理（用于证实 A2 的 GPU 绘制与交换确实已在 stop/interrupt 之后落地到底层缓冲）。
    func inspectUnderlyingFrontDrawableIgnoringShield() -> NativeRenderedObservation {
        guard let frontPresentedTexture else {
            return Self.clearedObservation()
        }
        return OffscreenNativeMetalDisplayProbe.inspectTexture(frontPresentedTexture)
    }

    func teardown() {
        pendingDrawables.removeAll()
        frontPresentedTexture = nil
        renderer.detachDisplayView(mtkView)
    }

    private static func clearedObservation() -> NativeRenderedObservation {
        NativeRenderedObservation(
            drawnSnapshot: nil,
            isCompletelyCleared: true,
            activeBoundingBox: nil,
            topLeftCorner: .clearBackground,
            topRightCorner: .clearBackground,
            bottomLeftCorner: .clearBackground,
            bottomRightCorner: .clearBackground,
            detectedSession: nil,
            detectedFrameSequence: nil
        )
    }
}
