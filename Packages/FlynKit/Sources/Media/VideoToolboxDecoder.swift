import CoreMedia
import CoreVideo
import DeviceCore
import Foundation
import VideoToolbox
import os

/// 视频管线统计数据（独立区分接收、解码与错误，便于性能与稳定性诊断）。
public struct VideoDecoderMetrics: Sendable, Equatable {
    public var receivedUnits: UInt64 = 0
    public var decodedFrames: UInt64 = 0
    public var droppedNonKeyframeWhileRecovering: UInt64 = 0
    public var droppedStaleCallbacks: UInt64 = 0
    public var decodeErrors: UInt64 = 0
    public var formatRebuilds: UInt64 = 0
    public var currentFormatGeneration: UInt64 = 0
}

public enum VideoDecoderEvent: Sendable, Equatable {
    case formatChanged(size: PixelSize, formatGeneration: UInt64)
    case decodeError(status: OSStatus, awaitingKeyframe: Bool)
    case recoveredWithKeyframe(frameID: UInt64)
}

/// 单台设备的 VideoToolbox 硬件解码器（ADR 0006：独立串行队列，不经过 MainActor 或 DeviceSession actor）。
///
/// 关键保证：
/// - 配置变更（分辨率或参数集变化）时递增 `formatGeneration` 并重建 `VTDecompressionSession`；
/// - 旧 `formatGeneration` 或旧 `SessionKey` 的异步解码回调会被直接丢弃，绝不覆盖新帧；
/// - 出现断流或解码错误后进入 `awaitingKeyframe` 状态，直到收到可独立解码的关键帧才恢复输出。
public final class VideoToolboxDecoder: @unchecked Sendable {
    public let deviceID: UUID
    public let frameSlot: LatestFrameSlot

    public typealias FrameCommitInterceptor = @Sendable (PresentedFrame, @escaping @Sendable () -> Bool) -> Void

    private struct EventHandlerBox: Sendable {
        var handler: (@Sendable (VideoDecoderEvent) -> Void)?
    }

    private struct CommitInterceptorBox: Sendable {
        var handler: FrameCommitInterceptor?
    }

    private let decodeQueue: DispatchQueue
    private let clock: any MonotonicClock
    private let onEventLock: OSAllocatedUnfairLock<EventHandlerBox>
    private let commitInterceptorLock: OSAllocatedUnfairLock<CommitInterceptorBox>
    private let metricsLock: OSAllocatedUnfairLock<VideoDecoderMetrics>

    // 以下状态仅在 decodeQueue 上读写。
    private var sessionKey: SessionKey
    private var orientation: VideoOrientation = .portrait0
    private var activeCrop: NormalizedRect = .full
    private var geometryID: UInt64 = 1
    private var nextFrameID: UInt64 = 1

    private var currentCodec: VideoCodecKind?
    private var parameterSets = ExtractedParameterSets()
    private var formatDescription: CMVideoFormatDescription?
    private var decompressionSession: VTDecompressionSession?
    private var formatGeneration: UInt64 = 0
    private var lastDecodedSize: PixelSize?
    private var awaitingKeyframe: Bool = true
    private var isInvalidated: Bool = false

    public init(
        deviceID: UUID,
        initialSession: SessionKey,
        frameSlot: LatestFrameSlot,
        clock: any MonotonicClock = SystemMonotonicClock()
    ) {
        self.deviceID = deviceID
        self.sessionKey = initialSession
        self.frameSlot = frameSlot
        self.clock = clock
        self.decodeQueue = DispatchQueue(
            label: "com.flyn.media.decoder.\(deviceID.uuidString)",
            qos: .userInteractive
        )
        self.onEventLock = OSAllocatedUnfairLock(initialState: EventHandlerBox())
        self.commitInterceptorLock = OSAllocatedUnfairLock(initialState: CommitInterceptorBox())
        self.metricsLock = OSAllocatedUnfairLock(initialState: VideoDecoderMetrics())
    }

    deinit {
        if let session = decompressionSession {
            VTDecompressionSessionInvalidate(session)
        }
    }

    public func setOnEvent(_ handler: (@Sendable (VideoDecoderEvent) -> Void)?) {
        let previous = onEventLock.withLock { box -> (@Sendable (VideoDecoderEvent) -> Void)? in
            let old = box.handler
            box.handler = handler
            return old
        }
        _ = previous
    }

    /// 设置解码完成后的提交拦截器（仅用于离线确定性测试暂扣已通过接收检查的在途帧并逐帧释放；生产环境保持 nil）。
    public func setFrameCommitInterceptor(_ interceptor: FrameCommitInterceptor?) {
        let previous = commitInterceptorLock.withLock { box -> FrameCommitInterceptor? in
            let old = box.handler
            box.handler = interceptor
            return old
        }
        _ = previous
    }

    public var metrics: VideoDecoderMetrics {
        metricsLock.withLock { $0 }
    }

    /// 切换会话代次（重连、换源）：使旧解码会话立即失效，并要求下一帧从关键帧恢复。
    public func reset(for newSession: SessionKey, clearDisplayedFrame: Bool = false) {
        decodeQueue.sync {
            isInvalidated = false
            sessionKey = newSession
            formatGeneration &+= 1
            geometryID &+= 1
            awaitingKeyframe = true
            parameterSets = ExtractedParameterSets()
            currentCodec = nil
            teardownSessionLocked()
            frameSlot.advanceWatermark(
                sessionGeneration: newSession.generation,
                formatGeneration: formatGeneration,
                clearExistingFrame: clearDisplayedFrame
            )
            metricsLock.withLock { $0.currentFormatGeneration = formatGeneration }
        }
    }

    /// 同一条底层视频流保持不断流时同步新的会话代次（例如切换仅投屏触发控制撤权递增代次），
    /// 保留现有参数集与硬件解码会话，仅单调推进帧槽位代次水位线。
    public func adoptSessionKey(_ newSession: SessionKey) {
        decodeQueue.sync {
            guard !isInvalidated, newSession.deviceID == deviceID, newSession.generation > sessionKey.generation else {
                return
            }
            sessionKey = newSession
            frameSlot.advanceWatermark(
                sessionGeneration: newSession.generation,
                formatGeneration: formatGeneration,
                clearExistingFrame: false
            )
        }
    }

    /// 更新当前帧的方向与有效裁剪区域（例如手机旋转或已知黑边元数据变化）。
    public func updateDisplayGeometry(
        orientation newOrientation: VideoOrientation,
        activeCrop newCrop: NormalizedRect = .full
    ) {
        decodeQueue.sync {
            if orientation != newOrientation || activeCrop != newCrop {
                orientation = newOrientation
                activeCrop = newCrop
                geometryID &+= 1
            }
        }
    }

    /// 标记码流中断：丢弃后续依赖帧，直到收到新的关键帧才恢复解码输出。
    public func markStreamInterrupted() {
        decodeQueue.sync {
            awaitingKeyframe = true
            if let session = decompressionSession {
                VTDecompressionSessionWaitForAsynchronousFrames(session)
            }
        }
    }

    /// 提交编码单元到专用解码队列（支持随帧绑定方向与有效裁剪区域，按序在同一队列应用）。
    public func enqueue(
        _ unit: EncodedVideoUnit,
        for expectedSession: SessionKey,
        orientation frameOrientation: VideoOrientation? = nil,
        visualOrientation frameVisualOrientation: VideoOrientation? = nil,
        activeCrop frameActiveCrop: NormalizedRect? = nil
    ) {
        decodeQueue.async { [weak self] in
            self?.decodeOnQueue(
                unit,
                expectedSession: expectedSession,
                frameOrientation: frameOrientation,
                frameVisualOrientation: frameVisualOrientation,
                frameActiveCrop: frameActiveCrop
            )
        }
    }

    /// 同步解码并等待 VideoToolbox 异步帧输出完成（主要用于确定性离线单测）。
    public func decodeSynchronously(
        _ unit: EncodedVideoUnit,
        for expectedSession: SessionKey,
        orientation frameOrientation: VideoOrientation? = nil,
        visualOrientation frameVisualOrientation: VideoOrientation? = nil,
        activeCrop frameActiveCrop: NormalizedRect? = nil
    ) {
        decodeQueue.sync {
            decodeOnQueue(
                unit,
                expectedSession: expectedSession,
                frameOrientation: frameOrientation,
                frameVisualOrientation: frameVisualOrientation,
                frameActiveCrop: frameActiveCrop
            )
            if let session = decompressionSession {
                VTDecompressionSessionWaitForAsynchronousFrames(session)
            }
        }
    }

    /// 按代次作用域使指定会话（及更早代次）失效并可选清空该代次画面：
    /// 先推进 `frameSlot` 最低有效代次水位线，再拆除归属旧代次的解码上下文；若解码器已切入更新代次则绝不误伤新会话。
    public func invalidateSession(
        throughGeneration invalidatedGeneration: UInt64,
        clearDisplayedFrame: Bool = true
    ) {
        if clearDisplayedFrame {
            frameSlot.invalidateSession(throughGeneration: invalidatedGeneration)
        }
        decodeQueue.sync {
            if clearDisplayedFrame {
                frameSlot.invalidateSession(throughGeneration: invalidatedGeneration)
            }
            guard sessionKey.generation <= invalidatedGeneration else {
                return
            }
            sessionKey = SessionKey(deviceID: deviceID, generation: invalidatedGeneration &+ 1)
            formatGeneration &+= 1
            geometryID &+= 1
            awaitingKeyframe = true
            parameterSets = ExtractedParameterSets()
            currentCodec = nil
            teardownSessionLocked()
            metricsLock.withLock { $0.currentFormatGeneration = formatGeneration }
        }
    }

    public func invalidate(clearDisplayedFrame: Bool = false) {
        decodeQueue.sync {
            if clearDisplayedFrame {
                frameSlot.invalidateSession(throughGeneration: sessionKey.generation)
            }
            isInvalidated = true
            formatGeneration &+= 1
            teardownSessionLocked()
        }
    }

    private func decodeOnQueue(
        _ unit: EncodedVideoUnit,
        expectedSession: SessionKey,
        frameOrientation: VideoOrientation? = nil,
        frameVisualOrientation: VideoOrientation? = nil,
        frameActiveCrop: NormalizedRect? = nil
    ) {
        guard !isInvalidated else { return }
        guard expectedSession == sessionKey else {
            metricsLock.withLock { $0.droppedStaleCallbacks &+= 1 }
            return
        }

        let targetOrientation = (frameOrientation?.isKnown == true) ? frameOrientation! : orientation
        let resolvedVisualOrientation = (frameVisualOrientation?.isKnown == true) ? frameVisualOrientation! : targetOrientation
        let targetCrop = frameActiveCrop ?? activeCrop
        if orientation != targetOrientation || activeCrop != targetCrop {
            orientation = targetOrientation
            activeCrop = targetCrop
            geometryID &+= 1
        }

        metricsLock.withLock { $0.receivedUnits &+= 1 }

        let nalUnits: [Data]
        switch unit.framing {
        case .annexB:
            nalUnits = VideoBitstreamParser.splitAnnexBNALUnits(unit.payload)
        case .lengthPrefixed4Byte:
            guard let parsed = try? VideoBitstreamParser.splitLengthPrefixedNALUnits(unit.payload) else {
                recordDecodeError(status: kVTInvalidSessionErr)
                return
            }
            nalUnits = parsed
        }

        guard !nalUnits.isEmpty else { return }

        let inspected = VideoBitstreamParser.inspectNALUnits(nalUnits, codec: unit.codec)
        let isKeyframe = unit.isKeyframe || inspected.containsKeyframe

        // 1. 若出现新的参数集或编码器切换，合并参数集并在变化时重建 VideoToolbox 会话。
        let codecChanged = currentCodec != unit.codec
        var paramsChanged = codecChanged
        if codecChanged {
            currentCodec = unit.codec
            parameterSets = ExtractedParameterSets()
        }

        if !inspected.parameterSets.vps.isEmpty && inspected.parameterSets.vps != parameterSets.vps {
            parameterSets.vps = inspected.parameterSets.vps
            paramsChanged = true
        }
        if !inspected.parameterSets.sps.isEmpty && inspected.parameterSets.sps != parameterSets.sps {
            parameterSets.sps = inspected.parameterSets.sps
            paramsChanged = true
        }
        if !inspected.parameterSets.pps.isEmpty && inspected.parameterSets.pps != parameterSets.pps {
            parameterSets.pps = inspected.parameterSets.pps
            paramsChanged = true
        }

        if paramsChanged && parameterSets.isComplete(for: unit.codec) {
            do {
                try rebuildSessionLocked(codec: unit.codec)
            } catch {
                recordDecodeError(status: kVTFormatDescriptionChangeNotSupportedErr)
                return
            }
        }

        // 纯配置包不含视频切片，处理完参数集后返回。
        if unit.isConfig && inspected.sliceNALUnits.isEmpty {
            return
        }
        guard !inspected.sliceNALUnits.isEmpty else { return }

        // 2. 积压或断流恢复期间必须等待独立关键帧。
        if awaitingKeyframe && !isKeyframe {
            metricsLock.withLock { $0.droppedNonKeyframeWhileRecovering &+= 1 }
            return
        }

        guard let formatDescription, let session = decompressionSession else {
            return
        }

        // 3. 构造 AVCC/HVCC 4 字节长前缀 CMBlockBuffer 与 CMSampleBuffer。
        let avccPayload = VideoBitstreamParser.makeLengthPrefixedData(from: inspected.sliceNALUnits)
        guard !avccPayload.isEmpty else { return }

        var blockBuffer: CMBlockBuffer?
        let createBlockStatus = avccPayload.withUnsafeBytes { rawBuffer -> OSStatus in
            guard let baseAddress = rawBuffer.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
            var buffer: CMBlockBuffer?
            let status1 = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: avccPayload.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: avccPayload.count,
                flags: 0,
                blockBufferOut: &buffer
            )
            guard status1 == kCMBlockBufferNoErr, let buffer else { return status1 }
            let status2 = CMBlockBufferReplaceDataBytes(
                with: baseAddress,
                blockBuffer: buffer,
                offsetIntoDestination: 0,
                dataLength: avccPayload.count
            )
            guard status2 == kCMBlockBufferNoErr else { return status2 }
            blockBuffer = buffer
            return kCMBlockBufferNoErr
        }

        guard createBlockStatus == kCMBlockBufferNoErr, let blockBuffer else {
            recordDecodeError(status: createBlockStatus)
            return
        }

        var timingInfo = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(unit.presentationTimestampNanoseconds), timescale: 1_000_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = avccPayload.count
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timingInfo,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )

        guard sampleStatus == noErr, let sampleBuffer else {
            recordDecodeError(status: sampleStatus)
            return
        }

        let capturedSession = sessionKey
        let capturedFormatGen = formatGeneration
        let capturedOrientation = orientation
        let capturedVisualOrientation = resolvedVisualOrientation
        let capturedCrop = activeCrop
        let capturedGeometryID = geometryID
        let capturedFrameID = nextFrameID
        nextFrameID &+= 1
        let receivedAt = clock.nowNanoseconds()
        let wasRecovering = awaitingKeyframe

        var infoFlags = VTDecodeInfoFlags()
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [._EnableAsynchronousDecompression],
            infoFlagsOut: &infoFlags
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard let self else { return }
            guard status == noErr, let pixelBuffer = imageBuffer else {
                self.recordDecodeError(status: status)
                return
            }

            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let snapshot = FrameSnapshot(
                session: capturedSession,
                frameID: capturedFrameID,
                geometryID: capturedGeometryID,
                sourceSize: PixelSize(width: width, height: height),
                orientation: capturedOrientation,
                activeCrop: capturedCrop,
                receivedAtNanoseconds: receivedAt,
                // 解码完成不等于实际呈现，presentedAt 仅由真实绘制/上屏呈现回调写入。
                presentedAtNanoseconds: nil
            )
            let frame = PresentedFrame(
                pixelBuffer: pixelBuffer,
                snapshot: snapshot,
                formatGeneration: capturedFormatGen,
                visualOrientation: capturedVisualOrientation
            )

            let commitDecodedFrame: @Sendable () -> Bool = { [weak self] in
                guard let self else { return false }
                let published = self.frameSlot.publish(frame)
                if published {
                    self.metricsLock.withLock { $0.decodedFrames &+= 1 }
                    if wasRecovering {
                        self.emitEvent(.recoveredWithKeyframe(frameID: capturedFrameID))
                    }
                } else {
                    self.metricsLock.withLock { $0.droppedStaleCallbacks &+= 1 }
                }
                return published
            }

            if let interceptor = self.commitInterceptorLock.withLock({ $0.handler }) {
                interceptor(frame, commitDecodedFrame)
            } else {
                _ = commitDecodedFrame()
            }
        }

        if decodeStatus == noErr {
            if awaitingKeyframe && isKeyframe {
                awaitingKeyframe = false
            }
        } else {
            recordDecodeError(status: decodeStatus)
        }
    }

    private func rebuildSessionLocked(codec: VideoCodecKind) throws {
        let newFormat = try VideoBitstreamParser.createFormatDescription(
            codec: codec,
            parameterSets: parameterSets
        )
        let dims = CMVideoFormatDescriptionGetDimensions(newFormat)
        let newSize = PixelSize(width: Int(dims.width), height: Int(dims.height))

        teardownSessionLocked()

        formatGeneration &+= 1
        if lastDecodedSize != newSize {
            lastDecodedSize = newSize
            geometryID &+= 1
        }
        formatDescription = newFormat
        awaitingKeyframe = true

        frameSlot.advanceWatermark(
            sessionGeneration: sessionKey.generation,
            formatGeneration: formatGeneration,
            clearExistingFrame: false
        )

        let destinationAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]

        let decoderSpec: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true
        ]

        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: newFormat,
            decoderSpecification: decoderSpec as CFDictionary,
            imageBufferAttributes: destinationAttributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        guard status == noErr, let session else {
            throw BitstreamParseError.unsupportedFormatDescription(status)
        }

        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        decompressionSession = session

        metricsLock.withLock { metrics in
            metrics.formatRebuilds &+= 1
            metrics.currentFormatGeneration = formatGeneration
        }
        emitEvent(.formatChanged(size: newSize, formatGeneration: formatGeneration))
    }

    private func teardownSessionLocked() {
        if let session = decompressionSession {
            VTDecompressionSessionInvalidate(session)
            decompressionSession = nil
        }
        formatDescription = nil
    }

    private func recordDecodeError(status: OSStatus) {
        decodeQueue.async { [weak self] in
            self?.awaitingKeyframe = true
        }
        metricsLock.withLock { $0.decodeErrors &+= 1 }
        emitEvent(.decodeError(status: status, awaitingKeyframe: true))
    }

    private func emitEvent(_ event: VideoDecoderEvent) {
        if let handler = onEventLock.withLock({ $0.handler }) {
            handler(event)
        }
    }
}
