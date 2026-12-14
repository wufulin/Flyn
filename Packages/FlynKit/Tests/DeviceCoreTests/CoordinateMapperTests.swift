import CoreGraphics
import DeviceCore
import Foundation
import Testing

@Suite("CoordinateMapper 单一坐标换算测试")
struct CoordinateMapperTests {
    private let deviceID = UUID()

    private func makeFrame(
        width: Int = 1080,
        height: Int = 2340,
        orientation: VideoOrientation = .portrait0,
        activeCrop: NormalizedRect = .full
    ) -> FrameSnapshot {
        FrameSnapshot(
            session: SessionKey(deviceID: deviceID, generation: 1),
            frameID: 1,
            geometryID: 1,
            sourceSize: PixelSize(width: width, height: height),
            orientation: orientation,
            activeCrop: activeCrop,
            receivedAtNanoseconds: 1_000
        )
    }

    @Test("文档示例：300x650 有效画面居中留白点击中心命中 (540, 1170)")
    func matchesDocumentedExample() throws {
        // 400 x 690 视口中，1080x2340（宽高比 300/650）等比适配后恰好为 300 x 650？
        // Wait: 690 * (1080/2340) = 318.46，如果视口是 400 x 650，则高为 650，宽为 300，minX = 50, minY = 0。
        let frame = makeFrame(width: 1080, height: 2340)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 400, height: 650), isTopLeftOrigin: true)
        let rect = try #require(CoordinateMapper.fittedContentRect(in: viewport.boundsSize, frame: frame))
        #expect(abs(rect.minX - 50) < 0.001)
        #expect(abs(rect.minY - 0) < 0.001)
        #expect(abs(rect.width - 300) < 0.001)
        #expect(abs(rect.height - 650) < 0.001)

        let result = try CoordinateMapper.map(
            viewPoint: CGPoint(x: 200, y: 325),
            viewport: viewport,
            frame: frame
        ).get()

        #expect(abs(result.displayNormalized.u - 0.5) < 0.0001)
        #expect(abs(result.displayNormalized.v - 0.5) < 0.0001)
        #expect(result.videoPixel == VideoPixelPoint(x: 540, y: 1170, videoWidth: 1080, videoHeight: 2340))
    }

    @Test("四角、中心与最远像素边界不超过 width-1 与 height-1")
    func cornersCenterAndMaxPixelClamping() throws {
        let frame = makeFrame(width: 1080, height: 2340)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 300, height: 650), isTopLeftOrigin: true)

        let topLeft = try CoordinateMapper.map(viewPoint: CGPoint(x: 0, y: 0), viewport: viewport, frame: frame).get()
        #expect(topLeft.videoPixel.x == 0 && topLeft.videoPixel.y == 0)

        let bottomRight = try CoordinateMapper.map(
            viewPoint: CGPoint(x: 299.9999, y: 649.9999),
            viewport: viewport,
            frame: frame
        ).get()
        #expect(bottomRight.videoPixel.x == 1079)
        #expect(bottomRight.videoPixel.y == 2339)

        // 右下精确边界 u == 1.0 或 v == 1.0 必须拒绝（规范要求 [0, 1)）。
        let exactRight = CoordinateMapper.map(viewPoint: CGPoint(x: 300, y: 325), viewport: viewport, frame: frame)
        let exactBottom = CoordinateMapper.map(viewPoint: CGPoint(x: 150, y: 650), viewport: viewport, frame: frame)
        #expect(exactRight == .failure(.outOfBounds))
        #expect(exactBottom == .failure(.outOfBounds))
    }

    @Test("拒绝左右留白和上下黑边区域点击")
    func rejectsLetterboxAndPillarboxClicks() {
        let frame = makeFrame(width: 1080, height: 2340)

        // 宽视口（左右 pillarbox 留白：有效区 x ∈ [50, 350)）。
        let wideViewport = SurfaceViewport(boundsSize: CGSize(width: 400, height: 650))
        #expect(CoordinateMapper.map(viewPoint: CGPoint(x: 49.9, y: 325), viewport: wideViewport, frame: frame) == .failure(.outOfBounds))
        #expect(CoordinateMapper.map(viewPoint: CGPoint(x: 350.0, y: 325), viewport: wideViewport, frame: frame) == .failure(.outOfBounds))

        // 窄高视口（上下 letterbox 留白：有效区宽 300，高 650，居中在 300x800 中 -> y ∈ [75, 725)）。
        let tallViewport = SurfaceViewport(boundsSize: CGSize(width: 300, height: 800))
        #expect(CoordinateMapper.map(viewPoint: CGPoint(x: 150, y: 74.9), viewport: tallViewport, frame: frame) == .failure(.outOfBounds))
        #expect(CoordinateMapper.map(viewPoint: CGPoint(x: 150, y: 725.0), viewport: tallViewport, frame: frame) == .failure(.outOfBounds))
    }

    @Test("四种旋转方向映射与反向投影自洽，未知方向拒绝输入")
    func rotationMappingAndUnknownOrientationRefusal() throws {
        // 源视频竖屏 1000 x 2000，顺时针旋转 90° 后展示为 2000 x 1000 横屏。
        let frame90 = makeFrame(width: 1000, height: 2000, orientation: .landscape90)
        let viewport90 = SurfaceViewport(boundsSize: CGSize(width: 600, height: 300))

        // 点击横屏右上角靠近 (u=0.9, v=0.1) -> 在竖屏源帧中对应 (u'=0.1, v'=0.1)
        let mapped90 = try CoordinateMapper.map(viewPoint: CGPoint(x: 540, y: 30), viewport: viewport90, frame: frame90).get()
        #expect(abs(mapped90.protocolNormalized.u - 0.1) < 0.001)
        #expect(abs(mapped90.protocolNormalized.v - 0.1) < 0.001)
        #expect(abs(mapped90.videoPixel.x - 100) <= 1)
        #expect(abs(mapped90.videoPixel.y - 200) <= 1)

        // 验证全部 4 个已知方向的往返一致。
        for orientation in [VideoOrientation.portrait0, .landscape90, .portrait180, .landscape270] {
            let sample = NormalizedPoint(u: 0.23, v: 0.71)
            let proto = try #require(CoordinateMapper.mapDisplayToProtocol(
                displayPoint: sample,
                orientation: orientation,
                activeCrop: NormalizedRect(x: 0.05, y: 0.1, width: 0.9, height: 0.8)
            ))
            let roundTripped = try #require(CoordinateMapper.mapProtocolToDisplay(
                protocolPoint: proto,
                orientation: orientation,
                activeCrop: NormalizedRect(x: 0.05, y: 0.1, width: 0.9, height: 0.8)
            ))
            #expect(abs(roundTripped.u - sample.u) < 1e-9)
            #expect(abs(roundTripped.v - sample.v) < 1e-9)
        }

        // 方向未知时禁止输入。
        let unknownFrame = makeFrame(orientation: .unknown)
        #expect(CoordinateMapper.map(viewPoint: CGPoint(x: 150, y: 300), viewport: viewport90, frame: unknownFrame) == .failure(.unknownGeometry))
    }

    @Test("AppKit 左下原点翻转、缩放平移逆变换与跨 Retina 逻辑点一致")
    func appKitOriginFlipZoomPanAndRetinaInvariance() throws {
        let frame = makeFrame(width: 1000, height: 2000)
        // 逻辑视口 300x600，缩放 2x，平移 (+30, -40)。
        // 中心 (150, 300) 移到 (180, 260)。在 2x 下点击 (180, 260) 应仍命中中心 (0.5, 0.5)。
        let topLeftViewport = SurfaceViewport(
            boundsSize: CGSize(width: 300, height: 600),
            zoomScale: 2.0,
            panOffset: CGPoint(x: 30, y: -40),
            isTopLeftOrigin: true
        )
        let bottomLeftViewport = SurfaceViewport(
            boundsSize: CGSize(width: 300, height: 600),
            zoomScale: 2.0,
            panOffset: CGPoint(x: 30, y: -40),
            isTopLeftOrigin: false
        )

        let resTopLeft = try CoordinateMapper.map(viewPoint: CGPoint(x: 180, y: 260), viewport: topLeftViewport, frame: frame).get()
        // 左下原点下 y = 600 - 260 = 340。
        let resBottomLeft = try CoordinateMapper.map(viewPoint: CGPoint(x: 180, y: 340), viewport: bottomLeftViewport, frame: frame).get()

        #expect(resTopLeft == resBottomLeft)
        #expect(resTopLeft.videoPixel == VideoPixelPoint(x: 500, y: 1000, videoWidth: 1000, videoHeight: 2000))
    }

    @Test("视频内部已知有效裁剪区域还原准确")
    func restoresKnownActiveCrop() throws {
        // 源视频 1000x1000 中，有效内容占中间 50% (x: 0.25..0.75, y: 0.1..0.9)。
        let crop = NormalizedRect(x: 0.25, y: 0.1, width: 0.5, height: 0.8)
        let frame = makeFrame(width: 1000, height: 1000, orientation: .portrait0, activeCrop: crop)
        // 裁剪后有效宽高为 500x800，视口恰好 250x400。
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 250, height: 400))

        let topLeft = try CoordinateMapper.map(viewPoint: CGPoint(x: 0, y: 0), viewport: viewport, frame: frame).get()
        #expect(abs(topLeft.protocolNormalized.u - 0.25) < 0.0001)
        #expect(abs(topLeft.protocolNormalized.v - 0.10) < 0.0001)
        #expect(topLeft.videoPixel == VideoPixelPoint(x: 250, y: 100, videoWidth: 1000, videoHeight: 1000))
    }
}
