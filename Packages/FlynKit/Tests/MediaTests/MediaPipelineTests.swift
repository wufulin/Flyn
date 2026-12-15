import AppKit
import CoreMedia
import CoreVideo
import DeviceCore
import Foundation
import Media
import Metal
import MetalKit
import Testing
import VideoToolbox
import os

/// 离线测试辅助：使用 VideoToolbox 本地编码几帧真实 H.264 Annex B 码流，验证解码、变分辨率与断流恢复。
private enum LocalH264FixtureEncoder {
    static func encodeAnnexBFrames(
        size: PixelSize,
        frameCount: Int,
        startPTSNanoseconds: UInt64 = 0
    ) throws -> [EncodedVideoUnit] {
        var session: VTCompressionSession?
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
            compressionSessionOut: &session
        )
        guard createStatus == noErr, let session else {
            throw BitstreamParseError.unsupportedFormatDescription(createStatus)
        }
        defer { VTCompressionSessionInvalidate(session) }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 30 as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(session)

        let unitsLock = OSAllocatedUnfairLock<[EncodedVideoUnit]>(initialState: [])

        for idx in 0..<frameCount {
            guard let pb = SyntheticFrameGenerator.makeBGRAPixelBuffer(
                state: .init(
                    title: "H264 回放",
                    subtitle: "离线编解码测试",
                    sourceSize: size,
                    frameIndex: UInt64(idx + 1)
                )
            ) else {
                continue
            }

            let ptsNS = startPTSNanoseconds + UInt64(idx) * 33_333_333
            let pts = CMTime(value: Int64(ptsNS), timescale: 1_000_000_000)
            let frameProps: CFDictionary? = (idx == 0)
                ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
                : nil

            let encodeStatus = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: pb,
                presentationTimeStamp: pts,
                duration: .invalid,
                frameProperties: frameProps,
                infoFlagsOut: nil
            ) { status, _, sampleBuffer in
                guard status == noErr, let sampleBuffer else { return }
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
                let notSync = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
                let isKeyframe = !notSync

                var nalUnits: [Data] = []
                if isKeyframe, let desc = CMSampleBufferGetFormatDescription(sampleBuffer) {
                    var count = 0
                    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                    for pIndex in 0..<count {
                        var ptr: UnsafePointer<UInt8>?
                        var len = 0
                        if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, parameterSetIndex: pIndex, parameterSetPointerOut: &ptr, parameterSetSizeOut: &len, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                           let ptr, len > 0 {
                            nalUnits.append(Data(bytes: ptr, count: len))
                        }
                    }
                }

                if let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) {
                    var totalLength = 0
                    var dataPointer: UnsafeMutablePointer<Int8>?
                    if CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLength, dataPointerOut: &dataPointer) == kCMBlockBufferNoErr,
                       let dataPointer, totalLength > 0 {
                        let rawAVCC = Data(bytes: dataPointer, count: totalLength)
                        if let slices = try? VideoBitstreamParser.splitLengthPrefixedNALUnits(rawAVCC) {
                            nalUnits.append(contentsOf: slices)
                        }
                    }
                }

                guard !nalUnits.isEmpty else { return }
                let annexB = VideoBitstreamParser.makeAnnexBData(from: nalUnits)
                unitsLock.withLock { list in
                    list.append(
                        EncodedVideoUnit(
                            codec: .h264,
                            framing: .annexB,
                            payload: annexB,
                            presentationTimestampNanoseconds: ptsNS,
                            isConfig: false,
                            isKeyframe: isKeyframe
                        )
                    )
                }
            }

            if encodeStatus != noErr {
                throw BitstreamParseError.unsupportedFormatDescription(encodeStatus)
            }
        }

        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        return unitsLock.withLock { $0 }
    }
}

@Suite("Media 码流解析、VideoToolbox 解码与预算测试")
struct MediaPipelineTests {

    @Test("Annex B 3/4 字节起始码与 AVCC 长前缀互转及 H.264/HEVC 参数集提取")
    func bitstreamParsingAndParameterSetExtraction() throws {
        // 构造混合 3 字节与 4 字节起始码的 H.264 Annex B 码流：SPS(7) + PPS(8) + IDR(5)。
        let sps = Data([0x67, 0x64, 0x00, 0x1F])
        let pps = Data([0x68, 0xEE, 0x3C, 0x80])
        let idr = Data([0x65, 0x88, 0x84, 0x00, 0x11])

        var annexB = Data([0x00, 0x00, 0x00, 0x01])
        annexB.append(sps)
        annexB.append(contentsOf: [0x00, 0x00, 0x01])
        annexB.append(pps)
        annexB.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        annexB.append(idr)

        let split = VideoBitstreamParser.splitAnnexBNALUnits(annexB)
        #expect(split == [sps, pps, idr])

        let inspected = VideoBitstreamParser.inspectNALUnits(split, codec: .h264)
        #expect(inspected.parameterSets.sps == [sps])
        #expect(inspected.parameterSets.pps == [pps])
        #expect(inspected.sliceNALUnits == [idr])
        #expect(inspected.containsKeyframe == true)

        let avcc = VideoBitstreamParser.makeLengthPrefixedData(from: split)
        let roundTripped = try VideoBitstreamParser.splitLengthPrefixedNALUnits(avcc)
        #expect(roundTripped == split)

        // 截断或非法长度前缀必须报错。
        #expect(throws: BitstreamParseError.truncatedLengthPrefix) {
            _ = try VideoBitstreamParser.splitLengthPrefixedNALUnits(Data([0x00, 0x01]))
        }
        #expect(throws: BitstreamParseError.invalidNALUnitLength) {
            _ = try VideoBitstreamParser.splitLengthPrefixedNALUnits(Data([0x00, 0x00, 0x00, 0x10, 0x65]))
        }

        // HEVC 参数集（VPS=32, SPS=33, PPS=34, IDR=19）提取验证。
        let vps = Data([32 << 1, 0x01, 0xAA])
        let hsps = Data([33 << 1, 0x01, 0xBB])
        let hpps = Data([34 << 1, 0x01, 0xCC])
        let hidr = Data([19 << 1, 0x01, 0xDD])
        let hevc = VideoBitstreamParser.inspectNALUnits([vps, hsps, hpps, hidr], codec: .hevc)
        #expect(hevc.parameterSets.isComplete(for: .hevc))
        #expect(hevc.containsKeyframe == true)
        #expect(hevc.sliceNALUnits == [hidr])
    }

    @Test("真实 VideoToolbox H.264 解码：支持旋转、变分辨率重建与断流关键帧恢复")
    func videoToolboxDecodesRotatesResizesAndRecoversAfterInterruption() throws {
        let deviceID = UUID()
        let sessionKey = SessionKey(deviceID: deviceID, generation: 1)
        let clock = ManualClock(initialNanoseconds: 5_000_000_000)
        let slot = LatestFrameSlot(deviceID: deviceID)
        let decoder = VideoToolboxDecoder(deviceID: deviceID, initialSession: sessionKey, frameSlot: slot, clock: clock)

        let eventsLock = OSAllocatedUnfairLock<[VideoDecoderEvent]>(initialState: [])
        decoder.setOnEvent { event in
            eventsLock.withLock { $0.append(event) }
        }

        // 1. 首段 320x640 H.264 码流（1 个 IDR + 2 个 P 帧）。
        let batch1 = try LocalH264FixtureEncoder.encodeAnnexBFrames(size: PixelSize(width: 320, height: 640), frameCount: 3)
        #expect(batch1.count == 3)
        for unit in batch1 {
            decoder.decodeSynchronously(unit, for: sessionKey)
        }

        let firstFrame = try #require(slot.readLatest())
        #expect(firstFrame.snapshot.sourceSize == PixelSize(width: 320, height: 640))
        #expect(firstFrame.snapshot.orientation == .portrait0)
        let initialFormatGen = firstFrame.formatGeneration
        let initialGeometryID = firstFrame.snapshot.geometryID

        // 2. 旋转画面方向并验证 geometryID 递增。
        decoder.updateDisplayGeometry(orientation: .landscape90)
        let rotatedBatch = try LocalH264FixtureEncoder.encodeAnnexBFrames(size: PixelSize(width: 320, height: 640), frameCount: 1, startPTSNanoseconds: 200_000_000)
        decoder.decodeSynchronously(rotatedBatch[0], for: sessionKey)
        let rotatedFrame = try #require(slot.readLatest())
        #expect(rotatedFrame.snapshot.orientation == .landscape90)
        #expect(rotatedFrame.snapshot.geometryID > initialGeometryID)

        // 3. 中途变分辨率为 480x864：应递增 formatGeneration 并重建解码器。
        let batch2 = try LocalH264FixtureEncoder.encodeAnnexBFrames(size: PixelSize(width: 480, height: 864), frameCount: 3, startPTSNanoseconds: 400_000_000)
        for unit in batch2 {
            decoder.decodeSynchronously(unit, for: sessionKey)
        }
        let resizedFrame = try #require(slot.readLatest())
        #expect(resizedFrame.snapshot.sourceSize == PixelSize(width: 480, height: 864))
        #expect(resizedFrame.formatGeneration > initialFormatGen)
        #expect(decoder.metrics.formatRebuilds >= 2)

        // 4. 模拟断流：非关键帧被丢弃，直到下一关键帧恢复。
        decoder.markStreamInterrupted()
        let nonKeyUnit = batch2.last!
        #expect(nonKeyUnit.isKeyframe == false)
        decoder.decodeSynchronously(nonKeyUnit, for: sessionKey)
        #expect(decoder.metrics.droppedNonKeyframeWhileRecovering >= 1)

        // 送入新的关键帧恢复输出。
        let recoveryBatch = try LocalH264FixtureEncoder.encodeAnnexBFrames(size: PixelSize(width: 480, height: 864), frameCount: 1, startPTSNanoseconds: 900_000_000)
        decoder.decodeSynchronously(recoveryBatch[0], for: sessionKey)
        let recoveredFrame = try #require(slot.readLatest())
        #expect(recoveredFrame.snapshot.frameID > resizedFrame.snapshot.frameID)

        // 5. 模拟旧 formatGeneration 的迟到回调：绝不能覆盖最新帧。
        let staleFrame = PresentedFrame(
            pixelBuffer: firstFrame.pixelBuffer,
            snapshot: firstFrame.snapshot,
            formatGeneration: initialFormatGen
        )
        #expect(slot.publish(staleFrame) == false)
        #expect(slot.readLatest()?.snapshot.frameID == recoveredFrame.snapshot.frameID)

        // 6. 验证从 LatestFrameSlot 内存截图输出与当前呈现帧版本一致。
        let capture = try #require(slot.captureCGImage())
        #expect(capture.snapshot.frameID == recoveredFrame.snapshot.frameID)
        #expect(capture.image.width == 480 && capture.image.height == 864)
    }

    @Test("ADR 0007 解码预算：不可见暂停绘制不虚减解码开销，超限时拒绝新流而不降级操控设备")
    func decodeBudgetSeparatesDecodeFromRenderAndProtectsActiveControl() {
        let budget = DecodeBudget(maxActiveStreams: 2, maxDecodePixelsPerSecond: 150_000_000)
        let controlDevice = UUID()
        let previewDevice = UUID()
        let extraDevice = UUID()

        let controlEntry = StreamBudgetEntry(
            deviceID: controlDevice,
            tier: .control,
            sourceSize: PixelSize(width: 1080, height: 1920),
            decodeFPS: 60,
            renderFPS: 60,
            isVisible: true,
            isActiveControlTarget: true
        )
        // 1080 * 1920 * 60 = 124,416,000 px/s
        if case .admitted = budget.admit(controlEntry) {} else {
            Issue.record("首路操控流应通过准入")
        }

        // 将首路设为不可见：绘制吞吐变为 0，但解码吞吐仍占 124.4M px/s。
        budget.updateVisibility(for: controlDevice, isVisible: false, renderFPS: 0)
        let snapAfterHide = budget.snapshot()
        #expect(snapAfterHide.totalRenderPixelsPerSecond == 0)
        #expect(snapAfterHide.totalDecodePixelsPerSecond == 124_416_000)

        // 加入第二路预览流超出 150M 预算，应被拒绝且保留原操控流。
        let heavyPreview = StreamBudgetEntry(
            deviceID: previewDevice,
            tier: .preview,
            sourceSize: PixelSize(width: 1080, height: 1920),
            decodeFPS: 30,
            renderFPS: 30
        )
        if case .rejected = budget.admit(heavyPreview) {} else {
            Issue.record("超预算的新流应被拒绝")
        }

        // 加入轻量的总览流（720x1280 @ 15fps = 13.8M）应通过。
        let lightOverview = StreamBudgetEntry(
            deviceID: previewDevice,
            tier: .overview,
            sourceSize: PixelSize(width: 720, height: 1280),
            decodeFPS: 15,
            renderFPS: 15
        )
        if case .admitted = budget.admit(lightOverview) {} else {
            Issue.record("预算内的总览流应通过")
        }

        // 超出最大路数上限（2 路）时拒绝第 3 路。
        let third = StreamBudgetEntry(
            deviceID: extraDevice,
            tier: .overview,
            sourceSize: PixelSize(width: 360, height: 640),
            decodeFPS: 15,
            renderFPS: 15
        )
        if case .rejected(_, let activeCount, let maxStreams) = budget.admit(third) {
            #expect(activeCount == 2 && maxStreams == 2)
        } else {
            Issue.record("超过最大路数上限应被拒绝")
        }
    }

    @Test("MetalVideoRenderer 着色器编译与几何 Uniforms 一致性校验")
    func metalRendererUniformsAndShaderCompilation() throws {
        let deviceID = UUID()
        let frame = FrameSnapshot(
            session: SessionKey(deviceID: deviceID, generation: 1),
            frameID: 1,
            geometryID: 1,
            sourceSize: PixelSize(width: 1080, height: 2340),
            orientation: .landscape90,
            activeCrop: .full,
            receivedAtNanoseconds: 100
        )
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 800, height: 400))
        let uniforms = try #require(MetalVideoRenderer.makeUniforms(viewport: viewport, frame: frame, pixelBuffer: nil))
        #expect(uniforms.rotationSteps == 1)
        #expect(uniforms.viewportRect.z > 0 && uniforms.viewportRect.w > 0)

        if let mtlDevice = MTLCreateSystemDefaultDevice() {
            let slotA = LatestFrameSlot(deviceID: deviceID)
            let bindingA = SurfaceBindingKey(windowID: "window.main", surfaceID: UUID(), bindingGeneration: 1, deviceID: deviceID)
            let renderer = try MetalVideoRenderer(device: mtlDevice, frameSlot: slotA, bindingKey: bindingA)
            #expect(renderer.renderedDrawCount == 0)
            #expect(renderer.frameSlot === slotA)
            #expect(renderer.currentBindingKey == bindingA)

            // 验证运行时帧槽重绑（Rune 静态审查项：DeviceMetalSurfaceView.updateNSView 复用时必须切换帧槽与绑定代次）。
            let deviceB = UUID()
            let slotB = LatestFrameSlot(deviceID: deviceB)
            let bindingB = SurfaceBindingKey(windowID: "window.main", surfaceID: bindingA.surfaceID, bindingGeneration: 2, deviceID: deviceB)
            renderer.rebind(frameSlot: slotB, bindingKey: bindingB, onPresented: nil)
            #expect(renderer.frameSlot === slotB)
            #expect(renderer.currentBindingKey == bindingB)
        }
    }

    @Test("LatestFrameSlot 分开统计帧生成时间与真实上屏呈现时间，生产帧绝不伪造 presentedAt")
    func frameSlotSeparatesGenerationAndPresentationMetrics() throws {
        let deviceID = UUID()
        let slot = LatestFrameSlot(deviceID: deviceID)
        let pb = try #require(
            SyntheticFrameGenerator.makeBGRAPixelBuffer(
                state: .init(
                    title: "演示 A",
                    subtitle: "水印测试",
                    sourceSize: PixelSize(width: 240, height: 480),
                    frameIndex: 1,
                    watermarkID: "WM-A",
                    tapCount: 3,
                    sessionGeneration: 2
                )
            )
        )

        let generatedSnap = FrameSnapshot(
            session: SessionKey(deviceID: deviceID, generation: 2),
            frameID: 10,
            geometryID: 1,
            sourceSize: PixelSize(width: 240, height: 480),
            orientation: .portrait0,
            receivedAtNanoseconds: 1_000_000,
            presentedAtNanoseconds: nil
        )
        #expect(slot.publish(PresentedFrame(pixelBuffer: pb, snapshot: generatedSnap, formatGeneration: 1)))
        #expect(slot.readLatest()?.snapshot.presentedAtNanoseconds == nil)
        #expect(slot.timingMetrics.generatedFrameCount == 1)
        #expect(slot.timingMetrics.presentedFrameCount == 0)
        #expect(slot.timingMetrics.lastPresentedAtNanoseconds == nil)

        // 仅在真实上屏回执到达后递增 presentedFrameCount 并计算上屏延迟。
        let receipt = PresentationReceipt(
            binding: SurfaceBindingKey(windowID: "window.main", surfaceID: UUID(), bindingGeneration: 1, deviceID: deviceID),
            session: generatedSnap.session,
            frameID: 10,
            geometryID: 1,
            generatedAtNanoseconds: 1_000_000,
            presentedAtNanoseconds: 1_016_000
        )
        slot.recordPresented(receipt)
        #expect(slot.timingMetrics.presentedFrameCount == 1)
        #expect(slot.timingMetrics.lastPresentedAtNanoseconds == 1_016_000)
        #expect(slot.timingMetrics.lastPresentLatencyNanoseconds == 16_000)

        // 倒退时间回执被拒绝。
        let regressive = PresentationReceipt(
            binding: receipt.binding,
            session: generatedSnap.session,
            frameID: 9,
            geometryID: 1,
            generatedAtNanoseconds: 900_000,
            presentedAtNanoseconds: 1_005_000
        )
        slot.recordPresented(regressive)
        #expect(slot.timingMetrics.presentedFrameCount == 1)
        #expect(slot.timingMetrics.rejectedPresentationReceiptCount == 1)
    }

    @Test("P1-1 三时间戳换算、presentedAt==nil 拒绝、30fps 重绘唯一帧去重与掉线冻结零上报")
    func metalRendererThreeTimestampsDeduplicationAndFrozenSuppression() throws {
        let deviceID = UUID()
        let slot = LatestFrameSlot(deviceID: deviceID)
        let binding = SurfaceBindingKey(windowID: "window.main", surfaceID: UUID(), bindingGeneration: 1, deviceID: deviceID)
        let snapshot = FrameSnapshot(
            session: SessionKey(deviceID: deviceID, generation: 1),
            frameID: 42,
            geometryID: 1,
            sourceSize: PixelSize(width: 240, height: 480),
            orientation: .portrait0,
            receivedAtNanoseconds: 10_000_000_000,
            submittedAtNanoseconds: nil,
            presentedAtNanoseconds: nil
        )

        // 1. drawable.presentedTime <= 0 必须换算为 nil，绝不伪造上屏时间。
        #expect(MetalVideoRenderer.convertDrawablePresentedTimeToNanoseconds(0) == nil)
        #expect(MetalVideoRenderer.convertDrawablePresentedTimeToNanoseconds(-0.5) == nil)
        #expect(MetalVideoRenderer.convertDrawablePresentedTimeToNanoseconds(10.016) == 10_016_000_000)

        let missingReceipt = MetalVideoRenderer.makePresentationReceipt(
            binding: binding,
            snapshot: snapshot,
            submittedAtNanoseconds: 10_004_000_000,
            drawablePresentedTime: 0,
            callbackObservedAtNanoseconds: 10_020_000_000
        )
        #expect(missingReceipt.producedAtNanoseconds == 10_000_000_000)
        #expect(missingReceipt.submittedAtNanoseconds == 10_004_000_000)
        #expect(missingReceipt.presentedAtNanoseconds == nil)
        #expect(missingReceipt.callbackObservedAtNanoseconds == 10_020_000_000)
        #expect(slot.recordPresented(missingReceipt) == false)
        #expect(slot.timingMetrics.missingDisplayTimestampReceiptCount == 1)
        #expect(slot.timingMetrics.presentedFrameCount == 0)

        // 2. 合法三时间戳回执通过，且同一 (generation, binding, frameID) 重复上报被去重。
        slot.recordSubmitted(frameID: 42, producedAtNanoseconds: 10_000_000_000, submittedAtNanoseconds: 10_004_000_000)
        let validReceipt = MetalVideoRenderer.makePresentationReceipt(
            binding: binding,
            snapshot: snapshot,
            submittedAtNanoseconds: 10_004_000_000,
            drawablePresentedTime: 10.016,
            callbackObservedAtNanoseconds: 10_017_000_000
        )
        #expect(slot.recordPresented(validReceipt) == true)
        #expect(slot.recordPresented(validReceipt) == false)
        #expect(slot.timingMetrics.submittedFrameCount == 1)
        #expect(slot.timingMetrics.presentedFrameCount == 1)
        #expect(slot.timingMetrics.duplicatePresentationReceiptCount == 1)
        #expect(slot.timingMetrics.lastSubmitLatencyNanoseconds == 4_000_000)
        #expect(slot.timingMetrics.lastPresentLatencyNanoseconds == 16_000_000)

        // 3. MetalVideoRenderer 唯一帧提交去重与冻结态零上报。
        if let mtlDevice = MTLCreateSystemDefaultDevice() {
            let renderer = try MetalVideoRenderer(device: mtlDevice, frameSlot: slot, bindingKey: binding)
            #expect(renderer.claimUniqueSubmissionIfNeeded(snapshot: snapshot, bindingKey: binding, isFrozenForDisconnect: false) == true)
            // 30fps 重绘同一 15fps 帧必须跳过提交回执。
            #expect(renderer.claimUniqueSubmissionIfNeeded(snapshot: snapshot, bindingKey: binding, isFrozenForDisconnect: false) == false)
            // 冻结期即便有不同帧号也不得提交回执。
            let nextSnap = FrameSnapshot(
                session: snapshot.session,
                frameID: 43,
                geometryID: 1,
                sourceSize: snapshot.sourceSize,
                orientation: .portrait0,
                receivedAtNanoseconds: 10_050_000_000
            )
            #expect(renderer.claimUniqueSubmissionIfNeeded(snapshot: nextSnap, bindingKey: binding, isFrozenForDisconnect: true) == false)
            // 重绑新 binding 后允许首次提交。
            let binding2 = SurfaceBindingKey(windowID: "window.main", surfaceID: binding.surfaceID, bindingGeneration: 2, deviceID: deviceID)
            renderer.rebind(frameSlot: slot, bindingKey: binding2, onPresented: nil)
            #expect(renderer.claimUniqueSubmissionIfNeeded(snapshot: snapshot, bindingKey: binding2, isFrozenForDisconnect: false) == true)
            // 若该次提交未获有效显示时间戳（presentedTime <= 0），释放占位后允许后续可见帧重试获取真实上屏时间。
            renderer.releaseUnpresentedSubmissionClaim(snapshot: snapshot, bindingKey: binding2)
            #expect(renderer.claimUniqueSubmissionIfNeeded(snapshot: snapshot, bindingKey: binding2, isFrozenForDisconnect: false) == true)
        }
    }

    @Test("默认合成画面为自然手机界面（复用原型素材），支持动态渲染与可控回显，仅投屏无回显")
    func realisticPhoneDefaultRenderAndTapEchoes() throws {
        func pixelFingerprint(_ pb: CVPixelBuffer) -> UInt64 {
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            guard let ptr = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            let total = CVPixelBufferGetBytesPerRow(pb) * CVPixelBufferGetHeight(pb)
            var h: UInt64 = 14695981039346656037
            var i = 0
            while i < total {
                h ^= UInt64(ptr[i])
                h = h &* 1099511628211
                i += 197
            }
            return h
        }

        // 默认风格应为 .realisticPhone，而非工程网格
        let stateA0 = SyntheticFrameGenerator.ReplayVisualState(
            title: "iPhone 15 Pro",
            subtitle: "可控回放 · 演示 A",
            sourceSize: PixelSize(width: 295, height: 639),
            frameIndex: 1,
            accentIndex: 0,
            isViewOnly: false,
            echoes: [],
            watermarkID: "WM-A",
            tapCount: 0,
            sessionGeneration: 1
        )
        #expect(stateA0.style == .realisticPhone)
        let pbA0 = try #require(SyntheticFrameGenerator.makeBGRAPixelBuffer(state: stateA0))

        // 带真实点按回显的 A 帧像素应与未点击时明显不同
        let stateA1 = SyntheticFrameGenerator.ReplayVisualState(
            title: "iPhone 15 Pro",
            subtitle: "可控回放 · 演示 A",
            sourceSize: PixelSize(width: 295, height: 639),
            frameIndex: 2,
            accentIndex: 1,
            isViewOnly: false,
            echoes: [
                ReplayTouchEcho(
                    sequence: 1,
                    protocolPoint: NormalizedPoint(u: 0.5, v: 0.5),
                    videoPixel: VideoPixelPoint(x: 148, y: 320, videoWidth: 295, videoHeight: 639),
                    timestampNanoseconds: 100,
                    label: "Tap #1"
                )
            ],
            watermarkID: "WM-A",
            tapCount: 1,
            sessionGeneration: 1
        )
        let pbA1 = try #require(SyntheticFrameGenerator.makeBGRAPixelBuffer(state: stateA1))
        #expect(pixelFingerprint(pbA0) != pixelFingerprint(pbA1))

        // 演示 B（Pixel 9 Pro）与演示 C（iPhone Air 仅投屏）均可稳定渲染自然界面
        let stateB = SyntheticFrameGenerator.ReplayVisualState(
            title: "Pixel 9 Pro",
            subtitle: "可控回放 · 演示 B",
            sourceSize: PixelSize(width: 320, height: 714),
            frameIndex: 5,
            accentIndex: 2,
            isViewOnly: false,
            echoes: [],
            watermarkID: "WM-B",
            tapCount: 0,
            sessionGeneration: 1
        )
        let stateC = SyntheticFrameGenerator.ReplayVisualState(
            title: "iPhone Air（仅投屏）",
            subtitle: "常驻仅投屏 · 演示 C",
            sourceSize: PixelSize(width: 270, height: 480),
            frameIndex: 5,
            accentIndex: 3,
            isViewOnly: true,
            echoes: [],
            watermarkID: "WM-C",
            tapCount: 0,
            sessionGeneration: 1
        )
        #expect(SyntheticFrameGenerator.makeBGRAPixelBuffer(state: stateB) != nil)
        #expect(SyntheticFrameGenerator.makeBGRAPixelBuffer(state: stateC) != nil)
    }

    @Test(
        "桌面实窗 Metal 上屏时序验收（需显式设置 FLYN_LIVE_DESKTOP_METAL_VALIDATION=1，不抢占焦点、不注入键鼠）",
        .enabled(if: ProcessInfo.processInfo.environment["FLYN_LIVE_DESKTOP_METAL_VALIDATION"] == "1")
    )
    @MainActor
    func desktopRealWindowMetalPresentationTiming() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if !app.isRunning {
            app.finishLaunching()
        }

        let mtlDevice = try #require(MTLCreateSystemDefaultDevice(), "系统无可用 Metal 设备")
        let deviceID = UUID()
        let sessionKey = SessionKey(deviceID: deviceID, generation: 1)
        let slot = LatestFrameSlot(deviceID: deviceID)
        let clock = SystemMonotonicClock()
        let surfaceID = UUID()
        let binding = SurfaceBindingKey(
            windowID: "desktop.validation",
            surfaceID: surfaceID,
            bindingGeneration: 1,
            deviceID: deviceID
        )

        let receiptsLock = OSAllocatedUnfairLock<[PresentationReceipt]>(initialState: [])
        let renderer = try MetalVideoRenderer(
            device: mtlDevice,
            frameSlot: slot,
            bindingKey: binding,
            clock: clock
        ) { receipt in
            receiptsLock.withLock { $0.append(receipt) }
        }

        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 100, y: 100, width: 1200, height: 800)
        let winSize = NSSize(width: 248, height: 540)
        let winOrigin = NSPoint(
            x: screenFrame.maxX - winSize.width - 40,
            y: screenFrame.minY + 40
        )
        let window = NSWindow(
            contentRect: NSRect(origin: winOrigin, size: winSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .transient]
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false

        let mtkView = MTKView(frame: NSRect(origin: .zero, size: winSize), device: mtlDevice)
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.preferredFramesPerSecond = 60
        mtkView.enableSetNeedsDisplay = false
        mtkView.delegate = renderer
        mtkView.isPaused = false
        window.contentView = mtkView
        window.orderFrontRegardless()
        window.displayIfNeeded()
        CATransaction.flush()

        func drainAppEvents(milliseconds: Double) {
            let until = Date(timeIntervalSinceNow: milliseconds / 1000.0)
            while let event = app.nextEvent(matching: .any, until: until, inMode: .default, dequeue: true) {
                app.sendEvent(event)
                if Date() >= until { break }
            }
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.002))
        }

        defer {
            mtkView.isPaused = true
            mtkView.delegate = nil
            window.orderOut(nil)
            window.close()
            drainAppEvents(milliseconds: 50)
        }

        // 等待窗口首次 CoreAnimation 合成上屏就绪，避免首帧被 WindowServer 判为预提交态。
        for _ in 0..<3 {
            mtkView.draw()
            drainAppEvents(milliseconds: 20)
        }

        // 通过真实 VideoToolbox H.264 硬件解码产出 NV12 帧并送入真实桌面 Metal 窗口上屏。
        let decoder = VideoToolboxDecoder(
            deviceID: deviceID,
            initialSession: sessionKey,
            frameSlot: slot,
            clock: clock
        )
        let encodedFrames = try LocalH264FixtureEncoder.encodeAnnexBFrames(
            size: PixelSize(width: 496, height: 1080),
            frameCount: 15
        )
        #expect(encodedFrames.count == 15)

        for (index, unit) in encodedFrames.enumerated() {
            decoder.decodeSynchronously(unit, for: sessionKey)
            let deadline = Date(timeIntervalSinceNow: 0.30)
            while Date() < deadline {
                mtkView.draw()
                drainAppEvents(milliseconds: 16)
                let validCount = receiptsLock.withLock { list in
                    list.filter { $0.presentedAtNanoseconds != nil }.count
                }
                if validCount > index {
                    break
                }
            }
        }

        // 额外以 60fps 重绘同一最新帧 200ms，检验不会虚增 presentedFrameCount（唯一帧去重）。
        let settleDeadline = Date(timeIntervalSinceNow: 0.20)
        while Date() < settleDeadline {
            mtkView.draw()
            drainAppEvents(milliseconds: 16)
        }

        let drawCountBeforeFreeze = renderer.renderedDrawCount
        let presentedBeforeFreeze = slot.timingMetrics.presentedFrameCount

        // 冻结态（模拟掉线）：允许继续重绘末帧，但必须 0 上报新呈现回执。
        slot.setFrozenForDisconnect(true)
        let freezeDeadline = Date(timeIntervalSinceNow: 0.15)
        while Date() < freezeDeadline {
            mtkView.draw()
            drainAppEvents(milliseconds: 16)
        }
        let presentedAfterFreeze = slot.timingMetrics.presentedFrameCount
        let receipts = receiptsLock.withLock { $0 }
        let metrics = slot.timingMetrics

        let validReceipts = receipts.filter { $0.presentedAtNanoseconds != nil }
        let submitLatenciesMs = validReceipts.compactMap { $0.submitLatencyNanoseconds }.map { Double($0) / 1_000_000.0 }.sorted()
        let presentLatenciesMs = validReceipts.compactMap { $0.presentationLatencyNanoseconds }.map { Double($0) / 1_000_000.0 }.sorted()
        let gpuToDisplayMs = validReceipts.compactMap { r -> Double? in
            guard let sub = r.submittedAtNanoseconds, let pres = r.presentedAtNanoseconds, pres >= sub else { return nil }
            return Double(pres - sub) / 1_000_000.0
        }.sorted()

        func pct(_ values: [Double], _ p: Double) -> Double {
            guard !values.isEmpty else { return -1 }
            let idx = min(values.count - 1, max(0, Int(ceil(Double(values.count) * p)) - 1))
            return values[idx]
        }

        print(
            """
            [DESKTOP_METAL_VALIDATION] gpu=\(mtlDevice.name) framesEncoded=\(encodedFrames.count) \
            drawCount=\(drawCountBeforeFreeze) receipts=\(receipts.count) validPresented=\(validReceipts.count) \
            slotPresented=\(metrics.presentedFrameCount) missingDisplayTs=\(metrics.missingDisplayTimestampReceiptCount) \
            rejected=\(metrics.rejectedPresentationReceiptCount) duplicate=\(metrics.duplicatePresentationReceiptCount) \
            submitP50Ms=\(String(format: "%.2f", pct(submitLatenciesMs, 0.50))) submitP95Ms=\(String(format: "%.2f", pct(submitLatenciesMs, 0.95))) \
            gpuToDisplayP50Ms=\(String(format: "%.2f", pct(gpuToDisplayMs, 0.50))) gpuToDisplayP95Ms=\(String(format: "%.2f", pct(gpuToDisplayMs, 0.95))) \
            presentP50Ms=\(String(format: "%.2f", pct(presentLatenciesMs, 0.50))) presentP95Ms=\(String(format: "%.2f", pct(presentLatenciesMs, 0.95))) \
            frozenDelta=\(presentedAfterFreeze - presentedBeforeFreeze)
            """
        )

        #expect(drawCountBeforeFreeze >= 1)
        #expect(validReceipts.count >= 5, "真实桌面窗口应收到多帧有效的 MTLDrawable.presentedTime 回执")
        #expect(metrics.missingDisplayTimestampReceiptCount == 0)
        #expect(metrics.rejectedPresentationReceiptCount == 0)
        #expect(metrics.presentedFrameCount == UInt64(validReceipts.count))
        #expect(presentedAfterFreeze == presentedBeforeFreeze, "冻结期严禁上报新呈现回执")
        for r in validReceipts {
            let presentedAt = try #require(r.presentedAtNanoseconds)
            let submittedAt = try #require(r.submittedAtNanoseconds)
            #expect(submittedAt >= r.producedAtNanoseconds)
            #expect(presentedAt >= submittedAt)
        }
    }

    @Test("LatestFrameSlot 高频 publish 后清空 onFrameAvailable 绝不发生重抽象 thunk 栈溢出")
    func latestFrameSlotHighFrequencyPublishAndClearHandlerDoesNotOverflowStack() throws {
        let deviceID = UUID()
        let session = SessionKey(deviceID: deviceID, generation: 1)
        let slot = LatestFrameSlot(deviceID: deviceID)
        let pb = try #require(
            SyntheticFrameGenerator.makeBGRAPixelBuffer(
                state: .init(title: "Stress", subtitle: "Slot", sourceSize: PixelSize(width: 64, height: 64), frameIndex: 1)
            )
        )

        let callbackCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        slot.setOnFrameAvailable { _ in
            callbackCount.withLock { $0 += 1 }
        }

        // 连续发布 10,000 帧后解绑回调（真机 60fps 约 2.7 分钟规模）：若 OSAllocatedUnfairLock 直接存裸闭包会产生深层 thunk 链并在置 nil 时 SIGBUS。
        for i in 1...10_000 {
            let snap = FrameSnapshot(
                session: session,
                frameID: UInt64(i),
                geometryID: 1,
                sourceSize: PixelSize(width: 64, height: 64),
                orientation: .portrait0,
                receivedAtNanoseconds: UInt64(i) * 16_000_000
            )
            #expect(slot.publish(PresentedFrame(pixelBuffer: pb, snapshot: snap, formatGeneration: 1)))
        }
        #expect(callbackCount.withLock { $0 } == 10_000)

        slot.setOnFrameAvailable(nil)
        #expect(slot.statistics.accepted == 10_000)
    }
}
