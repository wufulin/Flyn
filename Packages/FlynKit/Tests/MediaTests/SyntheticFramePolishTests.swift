import CoreGraphics
import CoreVideo
import DeviceCore
import Foundation
import Media
import Testing

@Suite("三路合成手机屏幕离屏渲染质量验证（A 4行图标 / B 搜索栏右侧图标 / C 630×1368 相册心形）")
struct SyntheticFramePolishTests {

    @Test("A/B/C 三路生产级 SyntheticFrameGenerator 精确输出 590×1278 / 640×1428 / 630×1368 且上中下各视觉区均有丰富绘制内容")
    func threeDeviceSyntheticFramesRenderExpectedDimensionsAndRichRegions() throws {
        let states: [(String, SyntheticFrameGenerator.ReplayVisualState)] = [
            (
                "A",
                SyntheticFrameGenerator.ReplayVisualState(
                    title: "iPhone 15 Pro",
                    subtitle: "本地回放",
                    sourceSize: PixelSize(width: 590, height: 1278),
                    frameIndex: 4,
                    accentIndex: 0,
                    isViewOnly: false,
                    watermarkID: "A"
                )
            ),
            (
                "B",
                SyntheticFrameGenerator.ReplayVisualState(
                    title: "Pixel 9 Pro",
                    subtitle: "本地回放",
                    sourceSize: PixelSize(width: 640, height: 1428),
                    frameIndex: 4,
                    accentIndex: 1,
                    isViewOnly: false,
                    watermarkID: "B"
                )
            ),
            (
                "C",
                SyntheticFrameGenerator.ReplayVisualState(
                    title: "iPhone Air",
                    subtitle: "仅投屏",
                    sourceSize: PixelSize(width: 630, height: 1368),
                    frameIndex: 4,
                    accentIndex: 2,
                    isViewOnly: true,
                    watermarkID: "C"
                )
            )
        ]

        for (label, state) in states {
            let buffer = try #require(
                SyntheticFrameGenerator.makeBGRAPixelBuffer(state: state),
                "\(label) 合成帧生成失败"
            )
            let width = state.sourceSize.width
            let height = state.sourceSize.height
            #expect(CVPixelBufferGetWidth(buffer) == width)
            #expect(CVPixelBufferGetHeight(buffer) == height)

            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRow(buffer)

            // 分别采样顶区（小组件/顶栏）、中区（图标网格/主照片）与底区（Dock/搜索栏/相册底栏），确认非纯色空白
            let bands: [(String, Range<Int>)] = [
                ("top", (height / 10)..<(height / 3)),
                ("mid", (height / 3)..<(height * 2 / 3)),
                ("bottom", (height * 3 / 4)..<(height * 19 / 20))
            ]
            for (bandName, yRange) in bands {
                var distinctColors = Set<UInt32>()
                for y in stride(from: yRange.lowerBound, to: yRange.upperBound, by: 6) {
                    for x in stride(from: width / 10, to: width * 9 / 10, by: 6) {
                        let offset = y * bpr + x * 4
                        let b = UInt32(base[offset]) >> 4
                        let g = UInt32(base[offset + 1]) >> 4
                        let r = UInt32(base[offset + 2]) >> 4
                        distinctColors.insert((r << 8) | (g << 4) | b)
                    }
                }
                #expect(distinctColors.count >= 8, "\(label) \(bandName) 区域颜色层次过少（\(distinctColors.count)）")
            }
        }
    }
}
