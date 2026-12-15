import CoreGraphics
import CoreText
import CoreVideo
import DeviceCore
import Foundation
import ImageIO

/// 生成确定性离线回放与测试 CVPixelBuffer（BGRA）：
/// - 默认 `.realisticPhone` 模式：复用原型的本地壁纸与风景素材（`walls.webp`、`travel.webp`），
///   渲染自然、清晰的 iOS/Android 手机界面，包含平滑动态指针/帧变化与真实触控回显涟漪（无工程测试网格）；
/// - 可选 `.diagnosticGrid` 模式：供纯诊断工具使用。
public enum SyntheticFrameGenerator {
    public enum VisualStyle: String, Sendable {
        case realisticPhone
        case diagnosticGrid
    }

    public struct ReplayVisualState: Sendable {
        public let title: String
        public let subtitle: String
        public let sourceSize: PixelSize
        public let frameIndex: UInt64
        public let accentIndex: Int
        public let isViewOnly: Bool
        public let echoes: [ReplayTouchEcho]
        public let watermarkID: String
        public let tapCount: Int
        public let sessionGeneration: UInt64
        public let isFrozenDisconnected: Bool
        public let style: VisualStyle

        public init(
            title: String,
            subtitle: String,
            sourceSize: PixelSize,
            frameIndex: UInt64,
            accentIndex: Int = 0,
            isViewOnly: Bool = false,
            echoes: [ReplayTouchEcho] = [],
            watermarkID: String = "",
            tapCount: Int = 0,
            sessionGeneration: UInt64 = 1,
            isFrozenDisconnected: Bool = false,
            style: VisualStyle = .realisticPhone
        ) {
            self.title = title
            self.subtitle = subtitle
            self.sourceSize = sourceSize
            self.frameIndex = frameIndex
            self.accentIndex = accentIndex
            self.isViewOnly = isViewOnly
            self.echoes = echoes
            self.watermarkID = watermarkID
            self.tapCount = tapCount
            self.sessionGeneration = sessionGeneration
            self.isFrozenDisconnected = isFrozenDisconnected
            self.style = style
        }
    }

    private enum AssetCache {
        static let wallsImage: CGImage? = loadBundledImage(named: "walls", ext: "webp")
        static let travelImage: CGImage? = loadBundledImage(named: "travel", ext: "webp")

        private static func loadBundledImage(named name: String, ext: String) -> CGImage? {
            guard let url = Bundle.module.url(forResource: name, withExtension: ext),
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                return nil
            }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
    }

    /// 生成可用于 Metal 渲染与 VideoToolbox 编码的 BGRA CVPixelBuffer。
    public static func makeBGRAPixelBuffer(state: ReplayVisualState) -> CVPixelBuffer? {
        let width = max(64, state.sourceSize.width)
        let height = max(64, state.sourceSize.height)

        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]

        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }

        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let ctx = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        // 统一转为左上原点坐标系，与协议坐标和 CoordinateMapper 严格一致。
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)

        let w = CGFloat(width)
        let h = CGFloat(height)

        switch state.style {
        case .realisticPhone:
            drawRealisticPhone(in: ctx, width: w, height: h, state: state, colorSpace: colorSpace)
        case .diagnosticGrid:
            drawDiagnosticGrid(in: ctx, width: w, height: h, state: state, colorSpace: colorSpace)
        }

        return pixelBuffer
    }

    // MARK: - 默认正常手机界面渲染（复用原型壁纸与照片素材，零测试网格）

    private static func drawRealisticPhone(
        in ctx: CGContext,
        width w: CGFloat,
        height h: CGFloat,
        state: ReplayVisualState,
        colorSpace: CGColorSpace
    ) {
        // 统一以原型 390 pt 逻辑宽度等比缩放，保证不同分辨率设备比例与排版自然。
        let scale = min(w / 390.0, h / 690.0)
        let logicalW = w / scale
        let logicalH = h / scale

        ctx.saveGState()
        ctx.scaleBy(x: scale, y: scale)

        let roleTag = state.watermarkID
        if state.isViewOnly || roleTag == "WM-C" {
            drawIPhonePhotosScreen(in: ctx, w: logicalW, h: logicalH, state: state, colorSpace: colorSpace)
        } else if roleTag == "WM-B" || state.title.contains("Pixel") {
            drawPixelHomeScreen(in: ctx, w: logicalW, h: logicalH, state: state, colorSpace: colorSpace)
        } else if roleTag == "WM-D" || state.title.contains("Galaxy") {
            drawGalaxyHomeScreen(in: ctx, w: logicalW, h: logicalH, state: state, colorSpace: colorSpace)
        } else {
            drawIPhoneHomeScreen(in: ctx, w: logicalW, h: logicalH, state: state, colorSpace: colorSpace)
        }

        ctx.restoreGState()

        // 触控回显涟漪（仅可控设备，严格按真实协议归一化坐标 (u, v) 绘制，不遮挡四角）。
        if !state.isViewOnly && !state.echoes.isEmpty {
            let echoRadius = max(14, min(w, h) * 0.042)
            for (index, echo) in state.echoes.suffix(4).enumerated() {
                let alpha = CGFloat(index + 1) / CGFloat(min(state.echoes.count, 4) + 1)
                let cx = CGFloat(echo.protocolPoint.u) * w
                let cy = CGFloat(echo.protocolPoint.v) * h
                ctx.setFillColor(CGColor(red: 0.12, green: 0.54, blue: 1.0, alpha: 0.28 * alpha))
                ctx.fillEllipse(in: CGRect(x: cx - echoRadius, y: cy - echoRadius, width: echoRadius * 2, height: echoRadius * 2))
                ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.94 * alpha))
                ctx.setLineWidth(max(2.2, w / 210))
                ctx.strokeEllipse(in: CGRect(x: cx - echoRadius, y: cy - echoRadius, width: echoRadius * 2, height: echoRadius * 2))
            }

            if let latest = state.echoes.last {
                let pillW = min(w * 0.72, max(190, w * 0.56))
                let pillH = max(28, h * 0.032)
                let pillRect = CGRect(x: (w - pillW) * 0.5, y: h * 0.80, width: pillW, height: pillH)
                fillRoundedRect(in: ctx, rect: pillRect, radius: pillH * 0.5, color: CGColor(red: 0.06, green: 0.10, blue: 0.18, alpha: 0.80))
                drawCenteredText(
                    "点按 #\(state.tapCount) · (\(latest.videoPixel.x), \(latest.videoPixel.y))",
                    in: ctx,
                    center: CGPoint(x: pillRect.midX, y: pillRect.midY),
                    fontSize: max(12, pillH * 0.44),
                    color: CGColor(red: 0.94, green: 0.98, blue: 1.0, alpha: 0.98)
                )
            }
        }

        // 模拟掉线冻结态：半透明磨砂提示卡片，确保状态清晰可辨。
        if state.isFrozenDisconnected {
            ctx.setFillColor(CGColor(red: 0.05, green: 0.07, blue: 0.12, alpha: 0.52))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            let cardW = w * 0.76
            let cardH = max(84, h * 0.11)
            let cardRect = CGRect(x: (w - cardW) * 0.5, y: (h - cardH) * 0.5, width: cardW, height: cardH)
            fillRoundedRect(in: ctx, rect: cardRect, radius: 18, color: CGColor(red: 0.12, green: 0.14, blue: 0.20, alpha: 0.92))
            strokeRoundedRect(in: ctx, rect: cardRect, radius: 18, color: CGColor(red: 1.0, green: 0.42, blue: 0.42, alpha: 0.85), lineWidth: 2)
            drawCenteredText(
                "连接中断 · 画面已冻结",
                in: ctx,
                center: CGPoint(x: cardRect.midX, y: cardRect.minY + cardH * 0.36),
                fontSize: max(15, w * 0.044),
                color: CGColor(red: 1.0, green: 0.88, blue: 0.88, alpha: 1.0)
            )
            drawCenteredText(
                "代次 #\(state.sessionGeneration) · 等待手动恢复",
                in: ctx,
                center: CGPoint(x: cardRect.midX, y: cardRect.minY + cardH * 0.68),
                fontSize: max(12, w * 0.032),
                color: CGColor(red: 0.82, green: 0.88, blue: 0.96, alpha: 0.90)
            )
        }
    }

    // MARK: - 1. iPhone 15 Pro 主屏幕（蓝色波浪壁纸 + 天气/日历组件 + 彩色应用图标 + 实时指针）

    private static func drawIPhoneHomeScreen(
        in ctx: CGContext,
        w: CGFloat,
        h: CGFloat,
        state: ReplayVisualState,
        colorSpace: CGColorSpace
    ) {
        drawWallpaperSlice(in: ctx, sheet: AssetCache.wallsImage, cols: 3, rows: 1, index: 0, dest: CGRect(x: 0, y: 0, width: w, height: h), fallbackTop: (0.04, 0.20, 0.68), fallbackBottom: (0.02, 0.06, 0.32), colorSpace: colorSpace)

        let k = min(1.05, h / 844.0)
        drawStatusBar(in: ctx, w: w, isIOS: true, lightContent: true, frameIndex: state.frameIndex)

        // 天气组件
        let weatherRect = CGRect(x: 22, y: 78 * k, width: (w - 60) * 0.5, height: 152 * k)
        fillGradientRoundedRect(
            in: ctx,
            rect: weatherRect,
            radius: 26,
            top: CGColor(red: 0.26, green: 0.50, blue: 0.78, alpha: 0.88),
            bottom: CGColor(red: 0.30, green: 0.52, blue: 0.76, alpha: 0.90),
            colorSpace: colorSpace
        )
        strokeRoundedRect(in: ctx, rect: weatherRect, radius: 26, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.28), lineWidth: 1)
        drawText("北京市", in: ctx, at: CGPoint(x: weatherRect.minX + 16, y: weatherRect.minY + 18 * k), fontSize: 15, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.98))
        drawText("6°", in: ctx, at: CGPoint(x: weatherRect.minX + 16, y: weatherRect.minY + 42 * k), fontSize: 40, color: CGColor(red: 1, green: 1, blue: 1, alpha: 1.0))
        // 太阳图标
        let sunCenter = CGPoint(x: weatherRect.minX + 26, y: weatherRect.minY + 104 * k)
        ctx.setFillColor(CGColor(red: 1.0, green: 0.82, blue: 0.10, alpha: 1.0))
        ctx.fillEllipse(in: CGRect(x: sunCenter.x - 8, y: sunCenter.y - 8, width: 16, height: 16))
        drawText("最高 9°  最低 -1°", in: ctx, at: CGPoint(x: weatherRect.minX + 16, y: weatherRect.maxY - 26 * k), fontSize: 12.5, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.92))

        // 日历组件
        let calRect = CGRect(x: weatherRect.maxX + 16, y: 78 * k, width: (w - 60) * 0.5, height: 152 * k)
        fillRoundedRect(in: ctx, rect: calRect, radius: 26, color: CGColor(red: 0.98, green: 0.98, blue: 1.0, alpha: 0.96))
        drawText("周一", in: ctx, at: CGPoint(x: calRect.minX + 18, y: calRect.minY + 18 * k), fontSize: 15, color: CGColor(red: 0.92, green: 0.24, blue: 0.27, alpha: 1.0))
        drawText("14", in: ctx, at: CGPoint(x: calRect.minX + 16, y: calRect.minY + 44 * k), fontSize: 44, color: CGColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 1.0))
        drawText("2026 年 12 月", in: ctx, at: CGPoint(x: calRect.minX + 18, y: calRect.maxY - 28 * k), fontSize: 14, color: CGColor(red: 0.42, green: 0.42, blue: 0.46, alpha: 1.0))

        drawCenteredText("天气", in: ctx, center: CGPoint(x: weatherRect.midX, y: weatherRect.maxY + 14 * k), fontSize: 12.5, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))
        drawCenteredText("日历", in: ctx, center: CGPoint(x: calRect.midX, y: calRect.maxY + 14 * k), fontSize: 12.5, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))

        // 4×3 应用图标网格（含实时走动秒针的时钟图标）
        let appSpecs: [(label: String, top: (CGFloat, CGFloat, CGFloat), bottom: (CGFloat, CGFloat, CGFloat), kind: String)] = [
            ("视频", (0.35, 0.96, 0.50), (0.00, 0.74, 0.16), "video"),
            ("照片", (1.00, 1.00, 1.00), (0.96, 0.96, 0.98), "photos"),
            ("相机", (0.92, 0.93, 0.95), (0.62, 0.63, 0.66), "camera"),
            ("邮件", (0.02, 0.46, 0.98), (0.30, 0.80, 1.00), "mail"),
            ("时钟", (0.12, 0.13, 0.16), (0.04, 0.04, 0.06), "clock"),
            ("地图", (0.50, 0.88, 0.40), (0.28, 0.72, 0.98), "maps"),
            ("天气", (0.04, 0.48, 0.98), (0.36, 0.78, 1.00), "weather"),
            ("备忘录", (1.00, 0.82, 0.16), (0.98, 0.98, 0.96), "notes"),
            ("文件", (0.98, 0.99, 1.00), (0.90, 0.94, 1.00), "files"),
            ("播客", (0.90, 0.42, 0.98), (0.56, 0.16, 0.84), "podcast"),
            ("计算器", (0.32, 0.33, 0.36), (0.10, 0.10, 0.12), "calc"),
            ("设置", (0.82, 0.83, 0.86), (0.58, 0.59, 0.62), "settings")
        ]

        let iconSize: CGFloat = min(56, (w - 96) / 4.0)
        let colStep = (w - 44 - iconSize) / 3.0
        let gridStartY = calRect.maxY + 38 * k
        let rowStep = max(iconSize + 28, (h - gridStartY - 148 * k) / 3.0)

        for (i, app) in appSpecs.enumerated() {
            let col = CGFloat(i % 4)
            let row = CGFloat(i / 4)
            let rect = CGRect(x: 22 + col * colStep, y: gridStartY + row * rowStep, width: iconSize, height: iconSize)
            drawAppIcon(in: ctx, rect: rect, top: app.top, bottom: app.bottom, kind: app.kind, frameIndex: state.frameIndex, colorSpace: colorSpace, circular: false)
            drawCenteredText(app.label, in: ctx, center: CGPoint(x: rect.midX, y: rect.maxY + 12), fontSize: 12, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))
        }

        // 搜索胶囊
        let searchRect = CGRect(x: (w - 76) * 0.5, y: h - 134 * k, width: 76, height: 26)
        fillRoundedRect(in: ctx, rect: searchRect, radius: 13, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.22))
        drawCenteredText("搜索", in: ctx, center: CGPoint(x: searchRect.midX, y: searchRect.midY), fontSize: 12, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))

        // 底部 Dock
        let dockRect = CGRect(x: 14, y: h - 98 * k, width: w - 28, height: 82 * k)
        fillRoundedRect(in: ctx, rect: dockRect, radius: 30, color: CGColor(red: 0.92, green: 0.96, blue: 1.0, alpha: 0.30))
        strokeRoundedRect(in: ctx, rect: dockRect, radius: 30, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.22), lineWidth: 1)
        let dockIcons: [((CGFloat, CGFloat, CGFloat), (CGFloat, CGFloat, CGFloat), String)] = [
            ((0.34, 0.94, 0.48), (0.00, 0.74, 0.16), "phone"),
            ((0.22, 0.82, 0.98), (0.04, 0.38, 0.94), "safari"),
            ((0.40, 0.96, 0.50), (0.00, 0.76, 0.15), "messages"),
            ((1.00, 0.40, 0.46), (0.98, 0.10, 0.25), "music")
        ]
        let dockIconSize = min(iconSize, dockRect.height - 20)
        let dockStep = (dockRect.width - 36 - dockIconSize) / 3.0
        for (i, item) in dockIcons.enumerated() {
            let rect = CGRect(x: dockRect.minX + 18 + CGFloat(i) * dockStep, y: dockRect.midY - dockIconSize * 0.5, width: dockIconSize, height: dockIconSize)
            drawAppIcon(in: ctx, rect: rect, top: item.0, bottom: item.1, kind: item.2, frameIndex: state.frameIndex, colorSpace: colorSpace, circular: false)
        }

        // Home Indicator
        fillRoundedRect(in: ctx, rect: CGRect(x: (w - 130) * 0.5, y: h - 10, width: 130, height: 4.5), radius: 2.25, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.92))
    }

    // MARK: - 2. Pixel 9 Pro 主屏幕（暖桃色峡谷壁纸 + 花瓣实时走针时钟 + 圆形应用图标 + 搜索条）

    private static func drawPixelHomeScreen(
        in ctx: CGContext,
        w: CGFloat,
        h: CGFloat,
        state: ReplayVisualState,
        colorSpace: CGColorSpace
    ) {
        drawWallpaperSlice(in: ctx, sheet: AssetCache.wallsImage, cols: 3, rows: 1, index: 1, dest: CGRect(x: 0, y: 0, width: w, height: h), fallbackTop: (0.96, 0.76, 0.68), fallbackBottom: (0.82, 0.50, 0.36), colorSpace: colorSpace)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.10))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        let k = min(1.05, h / 844.0)
        drawStatusBar(in: ctx, w: w, isIOS: false, lightContent: false, frameIndex: state.frameIndex)

        // 顶部日期与天气
        let ink = CGColor(red: 0.10, green: 0.10, blue: 0.12, alpha: 0.95)
        drawText("12月14日周一", in: ctx, at: CGPoint(x: 26, y: 90 * k), fontSize: 21, color: ink)
        ctx.setFillColor(CGColor(red: 1.0, green: 0.80, blue: 0.12, alpha: 1.0))
        ctx.fillEllipse(in: CGRect(x: 28, y: 124 * k, width: 16, height: 16))
        drawText("8°C", in: ctx, at: CGPoint(x: 52, y: 123 * k), fontSize: 17, color: ink)

        // Pixel 花瓣大时钟（秒针按 frameIndex 平滑转动，直观验证持续动态帧）
        let clockCenter = CGPoint(x: w * 0.5, y: 295 * k)
        let clockRadius: CGFloat = min(104, w * 0.27)
        drawPixelScallopedClock(in: ctx, center: clockCenter, radius: clockRadius, frameIndex: state.frameIndex)

        // 两排圆形图标
        let row1: [(String, String)] = [("地图", "maps"), ("邮件", "mail"), ("相册", "photos"), ("音乐", "music")]
        let row2: [(String, String)] = [("", "phone"), ("", "messages"), ("", "safari"), ("", "camera")]
        let iconSize: CGFloat = min(56, (w - 96) / 4.0)
        let colStep = (w - 48 - iconSize) / 3.0

        let y1 = h - 252 * k
        for (i, item) in row1.enumerated() {
            let rect = CGRect(x: 24 + CGFloat(i) * colStep, y: y1, width: iconSize, height: iconSize)
            drawAppIcon(in: ctx, rect: rect, top: (1, 1, 1), bottom: (0.97, 0.97, 0.98), kind: item.1, frameIndex: state.frameIndex, colorSpace: colorSpace, circular: true)
            drawCenteredText(item.0, in: ctx, center: CGPoint(x: rect.midX, y: rect.maxY + 12), fontSize: 12, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
        }

        let y2 = h - 166 * k
        for (i, item) in row2.enumerated() {
            let rect = CGRect(x: 24 + CGFloat(i) * colStep, y: y2, width: iconSize, height: iconSize)
            drawAppIcon(in: ctx, rect: rect, top: (1, 1, 1), bottom: (0.97, 0.97, 0.98), kind: item.1, frameIndex: state.frameIndex, colorSpace: colorSpace, circular: true)
        }

        // 底部白色搜索栏
        let searchRect = CGRect(x: 22, y: h - 86 * k, width: w - 44, height: 48 * k)
        fillRoundedRect(in: ctx, rect: searchRect, radius: searchRect.height * 0.5, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
        ctx.setStrokeColor(CGColor(red: 0.25, green: 0.50, blue: 0.98, alpha: 1.0))
        ctx.setLineWidth(2.6)
        ctx.strokeEllipse(in: CGRect(x: searchRect.minX + 18, y: searchRect.midY - 8, width: 14, height: 14))
        ctx.move(to: CGPoint(x: searchRect.minX + 30, y: searchRect.midY + 4))
        ctx.addLine(to: CGPoint(x: searchRect.minX + 35, y: searchRect.midY + 9))
        ctx.strokePath()

        // 手势条
        fillRoundedRect(in: ctx, rect: CGRect(x: (w - 98) * 0.5, y: h - 10, width: 98, height: 4), radius: 2, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.92))
    }

    // MARK: - 3. iPhone Air 照片查看页（仅投屏 C：托斯卡纳风景大图 + 胶片缩略图带，匹配用户参考图第 3 屏）

    private static func drawIPhonePhotosScreen(
        in ctx: CGContext,
        w: CGFloat,
        h: CGFloat,
        state: ReplayVisualState,
        colorSpace: CGColorSpace
    ) {
        ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        drawStatusBar(in: ctx, w: w, isIOS: true, lightContent: false, frameIndex: state.frameIndex)

        // 顶部导航栏：托斯卡纳
        let headerY: CGFloat = 58
        drawCenteredText("托斯卡纳", in: ctx, center: CGPoint(x: w * 0.5, y: headerY), fontSize: 16, color: CGColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 1.0))
        drawCenteredText("6月22日 16:28", in: ctx, center: CGPoint(x: w * 0.5, y: headerY + 18), fontSize: 11.5, color: CGColor(red: 0.40, green: 0.42, blue: 0.46, alpha: 1.0))

        // 左上返回箭头
        ctx.setStrokeColor(CGColor(red: 0.04, green: 0.48, blue: 1.0, alpha: 1.0))
        ctx.setLineWidth(2.4)
        ctx.move(to: CGPoint(x: 26, y: headerY - 4))
        ctx.addLine(to: CGPoint(x: 18, y: headerY + 4))
        ctx.addLine(to: CGPoint(x: 26, y: headerY + 12))
        ctx.strokePath()

        // 主风景照片区域（复用 travel.webp 第 0 格托斯卡纳照片）
        let photoTop: CGFloat = 98
        let thumbH: CGFloat = 46
        let bottomToolbarH: CGFloat = 68
        let photoBottom = h - bottomToolbarH - thumbH - 18
        let photoRect = CGRect(x: 0, y: photoTop, width: w, height: max(120, photoBottom - photoTop))
        drawWallpaperSlice(in: ctx, sheet: AssetCache.travelImage, cols: 2, rows: 2, index: 0, dest: photoRect, fallbackTop: (0.20, 0.58, 0.92), fallbackBottom: (0.48, 0.66, 0.22), colorSpace: colorSpace)

        // 底部缩略图胶片条（带平滑微动进度指示，证明持续在线播放而不破坏观感）
        let thumbY = photoRect.maxY + 10
        let thumbCount = 7
        let thumbGap: CGFloat = 4
        let thumbW = (w - CGFloat(thumbCount + 1) * thumbGap) / CGFloat(thumbCount)
        let activeThumb = Int((state.frameIndex / 90) % 4)
        for i in 0..<thumbCount {
            let rect = CGRect(x: thumbGap + CGFloat(i) * (thumbW + thumbGap), y: thumbY, width: thumbW, height: thumbH)
            let sliceIdx = (i == 3) ? 0 : (i % 4)
            drawWallpaperSlice(in: ctx, sheet: AssetCache.travelImage, cols: 2, rows: 2, index: sliceIdx, dest: rect, fallbackTop: (0.25, 0.55, 0.85), fallbackBottom: (0.40, 0.62, 0.25), colorSpace: colorSpace)
            if i == 3 {
                strokeRoundedRect(in: ctx, rect: rect.insetBy(dx: -1.5, dy: -1.5), radius: 3, color: CGColor(red: 0.04, green: 0.48, blue: 1.0, alpha: 1.0), lineWidth: 2.2)
            }
        }

        // 极细平滑进度条（位于缩略图正下方 3 pt，提供稳定逐帧像素变化）
        let progress = CGFloat(state.frameIndex % 180) / 180.0
        let barY = thumbY + thumbH + 6
        fillRoundedRect(in: ctx, rect: CGRect(x: 24, y: barY, width: w - 48, height: 2.5), radius: 1.25, color: CGColor(red: 0.88, green: 0.90, blue: 0.94, alpha: 1.0))
        fillRoundedRect(in: ctx, rect: CGRect(x: 24, y: barY, width: (w - 48) * max(0.04, progress), height: 2.5), radius: 1.25, color: CGColor(red: 0.04, green: 0.48, blue: 1.0, alpha: 0.72))

        // 底部操作图标（分享 / 喜欢 / 信息 / 网格）
        let iconY = h - 38
        let blue = CGColor(red: 0.04, green: 0.48, blue: 1.0, alpha: 1.0)
        for (idx, cx) in [w * 0.14, w * 0.38, w * 0.62, w * 0.86].enumerated() {
            ctx.setStrokeColor(blue)
            ctx.setLineWidth(1.8)
            switch idx {
            case 0:
                ctx.stroke(CGRect(x: cx - 7, y: iconY - 4, width: 14, height: 12))
                ctx.move(to: CGPoint(x: cx, y: iconY + 1))
                ctx.addLine(to: CGPoint(x: cx, y: iconY - 11))
                ctx.strokePath()
            case 1:
                ctx.strokeEllipse(in: CGRect(x: cx - 7, y: iconY - 7, width: 14, height: 14))
                if activeThumb % 2 == 0 {
                    ctx.setFillColor(CGColor(red: 0.04, green: 0.48, blue: 1.0, alpha: 0.16))
                    ctx.fillEllipse(in: CGRect(x: cx - 5, y: iconY - 5, width: 10, height: 10))
                }
            case 2:
                ctx.strokeEllipse(in: CGRect(x: cx - 8, y: iconY - 8, width: 16, height: 16))
                drawCenteredText("i", in: ctx, center: CGPoint(x: cx, y: iconY), fontSize: 11, color: blue)
            default:
                ctx.stroke(CGRect(x: cx - 7, y: iconY - 7, width: 6, height: 6))
                ctx.stroke(CGRect(x: cx + 1, y: iconY - 7, width: 6, height: 6))
                ctx.stroke(CGRect(x: cx - 7, y: iconY + 1, width: 6, height: 6))
                ctx.stroke(CGRect(x: cx + 1, y: iconY + 1, width: 6, height: 6))
            }
        }

        fillRoundedRect(in: ctx, rect: CGRect(x: (w - 130) * 0.5, y: h - 10, width: 130, height: 4.5), radius: 2.25, color: CGColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 0.92))
    }

    // MARK: - 4. Galaxy S25 主屏幕（薄荷绿波浪壁纸，支持 4 屏演示）

    private static func drawGalaxyHomeScreen(
        in ctx: CGContext,
        w: CGFloat,
        h: CGFloat,
        state: ReplayVisualState,
        colorSpace: CGColorSpace
    ) {
        drawWallpaperSlice(in: ctx, sheet: AssetCache.wallsImage, cols: 3, rows: 1, index: 2, dest: CGRect(x: 0, y: 0, width: w, height: h), fallbackTop: (0.64, 0.88, 0.80), fallbackBottom: (0.34, 0.72, 0.62), colorSpace: colorSpace)
        let k = min(1.05, h / 844.0)
        drawStatusBar(in: ctx, w: w, isIOS: false, lightContent: false, frameIndex: state.frameIndex)

        let cardRect = CGRect(x: 24, y: 88 * k, width: 186, height: 146 * k)
        fillGradientRoundedRect(in: ctx, rect: cardRect, radius: 24, top: CGColor(red: 0.14, green: 0.45, blue: 0.74, alpha: 0.90), bottom: CGColor(red: 0.22, green: 0.55, blue: 0.77, alpha: 0.88), colorSpace: colorSpace)
        drawText("8°", in: ctx, at: CGPoint(x: cardRect.minX + 64, y: cardRect.minY + 22 * k), fontSize: 34, color: CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        drawText("北京市 · 晴间多云", in: ctx, at: CGPoint(x: cardRect.minX + 18, y: cardRect.minY + 76 * k), fontSize: 14, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
        drawText("最高 9°  最低 -1°", in: ctx, at: CGPoint(x: cardRect.minX + 18, y: cardRect.minY + 104 * k), fontSize: 13, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.88))

        let searchRect = CGRect(x: 20, y: h - 336 * k, width: w - 40, height: 48 * k)
        fillRoundedRect(in: ctx, rect: searchRect, radius: 24, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))

        let iconSize: CGFloat = min(56, (w - 96) / 4.0)
        let colStep = (w - 48 - iconSize) / 3.0
        for (i, item) in [("音乐", "music"), ("相册", "photos"), ("地图", "maps"), ("设置", "settings")].enumerated() {
            let rect = CGRect(x: 24 + CGFloat(i) * colStep, y: h - 246 * k, width: iconSize, height: iconSize)
            drawAppIcon(in: ctx, rect: rect, top: (0.98, 0.32, 0.42), bottom: (0.90, 0.10, 0.30), kind: item.1, frameIndex: state.frameIndex, colorSpace: colorSpace, circular: false)
            drawCenteredText(item.0, in: ctx, center: CGPoint(x: rect.midX, y: rect.maxY + 12), fontSize: 12, color: CGColor(red: 0.08, green: 0.10, blue: 0.12, alpha: 0.92))
        }
        for (i, kind) in ["phone", "messages", "safari", "camera"].enumerated() {
            let rect = CGRect(x: 24 + CGFloat(i) * colStep, y: h - 120 * k, width: iconSize, height: iconSize)
            drawAppIcon(in: ctx, rect: rect, top: (0.28, 0.88, 0.44), bottom: (0.04, 0.70, 0.18), kind: kind, frameIndex: state.frameIndex, colorSpace: colorSpace, circular: false)
        }
    }

    // MARK: - 共享手机绘制基元

    private static func drawWallpaperSlice(
        in ctx: CGContext,
        sheet: CGImage?,
        cols: Int,
        rows: Int,
        index: Int,
        dest: CGRect,
        fallbackTop: (CGFloat, CGFloat, CGFloat),
        fallbackBottom: (CGFloat, CGFloat, CGFloat),
        colorSpace: CGColorSpace
    ) {
        if let sheet {
            let sw = CGFloat(sheet.width) / CGFloat(cols)
            let sh = CGFloat(sheet.height) / CGFloat(rows)
            let col = CGFloat(index % cols)
            let row = CGFloat(index / cols)
            let ratio = max(dest.width / max(1, sw - 4), dest.height / max(1, sh - 4))
            let cropW = dest.width / ratio
            let cropH = dest.height / ratio
            let cropX = col * sw + (sw - cropW) * 0.5
            let cropY = row * sh + (sh - cropH) * 0.5
            if let cropped = sheet.cropping(to: CGRect(x: cropX, y: cropY, width: cropW, height: cropH)) {
                ctx.saveGState()
                ctx.clip(to: dest)
                // CGContext 当前处于左上原点翻转状态，画 CGImage 时局部翻正保证图片不倒置。
                ctx.translateBy(x: dest.minX, y: dest.maxY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: dest.width, height: dest.height))
                ctx.restoreGState()
                return
            }
        }
        let colors = [
            CGColor(red: fallbackTop.0, green: fallbackTop.1, blue: fallbackTop.2, alpha: 1),
            CGColor(red: fallbackBottom.0, green: fallbackBottom.1, blue: fallbackBottom.2, alpha: 1)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0, 1]) {
            ctx.saveGState()
            ctx.clip(to: dest)
            ctx.drawLinearGradient(grad, start: CGPoint(x: dest.midX, y: dest.minY), end: CGPoint(x: dest.midX, y: dest.maxY), options: [])
            ctx.restoreGState()
        }
    }

    private static func drawStatusBar(in ctx: CGContext, w: CGFloat, isIOS: Bool, lightContent: Bool, frameIndex: UInt64) {
        let fg = lightContent
            ? CGColor(red: 1, green: 1, blue: 1, alpha: 0.96)
            : CGColor(red: 0.06, green: 0.07, blue: 0.10, alpha: 0.96)
        drawText("9:41", in: ctx, at: CGPoint(x: 36, y: 18), fontSize: 15.5, color: fg)

        if isIOS {
            let islandW: CGFloat = 108
            let islandRect = CGRect(x: (w - islandW) * 0.5, y: 12, width: islandW, height: 30)
            fillRoundedRect(in: ctx, rect: islandRect, radius: 15, color: CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            // 灵动岛内摄像头微弱光学反光（同时随帧极轻微脉冲）
            let pulse: CGFloat = 0.25 + 0.15 * CGFloat(sin(Double(frameIndex) * 0.12))
            ctx.setFillColor(CGColor(red: 0.12, green: 0.22, blue: 0.45, alpha: pulse))
            ctx.fillEllipse(in: CGRect(x: islandRect.maxX - 24, y: islandRect.midY - 5, width: 10, height: 10))
        } else {
            ctx.setFillColor(CGColor(red: 0.04, green: 0.04, blue: 0.06, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: w * 0.5 - 8.5, y: 16, width: 17, height: 17))
        }

        // 信号格 + 电池
        for i in 0..<4 {
            let barH: CGFloat = 5 + CGFloat(i) * 2.5
            fillRoundedRect(in: ctx, rect: CGRect(x: w - 92 + CGFloat(i) * 5, y: 31 - barH, width: 3.4, height: barH), radius: 1.2, color: fg)
        }
        let batRect = CGRect(x: w - 50, y: 20, width: 22, height: 11.5)
        strokeRoundedRect(in: ctx, rect: batRect, radius: 3, color: fg, lineWidth: 1.1)
        fillRoundedRect(in: ctx, rect: CGRect(x: batRect.minX + 2, y: batRect.minY + 2, width: 16, height: 7.5), radius: 1.5, color: fg)
        fillRoundedRect(in: ctx, rect: CGRect(x: batRect.maxX + 1.2, y: batRect.midY - 2.2, width: 2, height: 4.4), radius: 1, color: fg)
    }

    private static func drawPixelScallopedClock(in ctx: CGContext, center: CGPoint, radius: CGFloat, frameIndex: UInt64) {
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y)
        ctx.beginPath()
        for deg in stride(from: 0, through: 360, by: 2) {
            let rad = CGFloat(deg) * .pi / 180.0
            let u = radius * (0.97 + 0.03 * cos(12 * rad))
            let pt = CGPoint(x: u * cos(rad), y: u * sin(rad))
            if deg == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
        }
        ctx.closePath()
        ctx.setFillColor(CGColor(red: 1.0, green: 0.93, blue: 0.89, alpha: 0.94))
        ctx.fillPath()

        // 12 刻度
        ctx.setStrokeColor(CGColor(red: 0.80, green: 0.51, blue: 0.40, alpha: 0.85))
        ctx.setLineWidth(2.2)
        for i in 0..<12 {
            let a = CGFloat(i) * 2 * .pi / 12.0
            ctx.move(to: CGPoint(x: sin(a) * radius * 0.74, y: -cos(a) * radius * 0.74))
            ctx.addLine(to: CGPoint(x: sin(a) * radius * 0.84, y: -cos(a) * radius * 0.84))
        }
        ctx.strokePath()

        // 时针 & 分针
        let handColor = CGColor(red: 0.35, green: 0.22, blue: 0.18, alpha: 1.0)
        ctx.setStrokeColor(handColor)
        ctx.setLineCap(.round)
        ctx.setLineWidth(6.5)
        ctx.move(to: .zero)
        ctx.addLine(to: CGPoint(x: -radius * 0.42, y: -radius * 0.16))
        ctx.strokePath()

        ctx.setLineWidth(5.5)
        ctx.move(to: .zero)
        ctx.addLine(to: CGPoint(x: -radius * 0.58, y: radius * 0.26))
        ctx.strokePath()

        // 平滑走动的秒针（每帧转动，客观验证 15fps 实时画面刷新）
        let secAngle = CGFloat(frameIndex % 180) * (2.0 * .pi / 180.0)
        ctx.setStrokeColor(CGColor(red: 0.93, green: 0.36, blue: 0.14, alpha: 1.0))
        ctx.setLineWidth(2.2)
        ctx.move(to: .zero)
        ctx.addLine(to: CGPoint(x: sin(secAngle) * radius * 0.68, y: -cos(secAngle) * radius * 0.68))
        ctx.strokePath()

        ctx.setFillColor(handColor)
        ctx.fillEllipse(in: CGRect(x: -4.5, y: -4.5, width: 9, height: 9))
        ctx.restoreGState()
    }

    private static func drawAppIcon(
        in ctx: CGContext,
        rect: CGRect,
        top: (CGFloat, CGFloat, CGFloat),
        bottom: (CGFloat, CGFloat, CGFloat),
        kind: String,
        frameIndex: UInt64,
        colorSpace: CGColorSpace,
        circular: Bool
    ) {
        let radius = circular ? rect.width * 0.5 : rect.width * 0.23
        fillGradientRoundedRect(
            in: ctx,
            rect: rect,
            radius: radius,
            top: CGColor(red: top.0, green: top.1, blue: top.2, alpha: 1),
            bottom: CGColor(red: bottom.0, green: bottom.1, blue: bottom.2, alpha: 1),
            colorSpace: colorSpace
        )
        strokeRoundedRect(in: ctx, rect: rect, radius: radius, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.28), lineWidth: 1.0)

        let cx = rect.midX
        let cy = rect.midY
        let r = rect.width * 0.26

        switch kind {
        case "clock":
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
            ctx.fillEllipse(in: rect.insetBy(dx: rect.width * 0.12, dy: rect.height * 0.12))
            let angle = CGFloat(frameIndex % 180) * (2.0 * .pi / 180.0)
            ctx.setStrokeColor(CGColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 1))
            ctx.setLineWidth(1.8)
            ctx.move(to: CGPoint(x: cx, y: cy))
            ctx.addLine(to: CGPoint(x: cx - r * 0.6, y: cy - r * 0.4))
            ctx.strokePath()
            ctx.setStrokeColor(CGColor(red: 0.96, green: 0.32, blue: 0.16, alpha: 1))
            ctx.setLineWidth(1.3)
            ctx.move(to: CGPoint(x: cx, y: cy))
            ctx.addLine(to: CGPoint(x: cx + sin(angle) * r * 1.15, y: cy - cos(angle) * r * 1.15))
            ctx.strokePath()
        case "photos":
            let petalColors: [(CGFloat, CGFloat, CGFloat)] = [
                (1.0, 0.58, 0.10), (1.0, 0.78, 0.04), (0.52, 0.80, 0.20), (0.12, 0.74, 0.54),
                (0.20, 0.55, 0.98), (0.44, 0.34, 0.82), (0.94, 0.28, 0.54), (0.98, 0.28, 0.22)
            ]
            for (i, c) in petalColors.enumerated() {
                let a = CGFloat(i) * 2 * .pi / CGFloat(petalColors.count)
                let px = cx + cos(a) * r * 0.72
                let py = cy + sin(a) * r * 0.72
                ctx.setFillColor(CGColor(red: c.0, green: c.1, blue: c.2, alpha: 0.88))
                ctx.fillEllipse(in: CGRect(x: px - r * 0.42, y: py - r * 0.42, width: r * 0.84, height: r * 0.84))
            }
        case "camera":
            fillRoundedRect(in: ctx, rect: CGRect(x: cx - r * 1.25, y: cy - r * 0.85, width: r * 2.5, height: r * 1.75), radius: 5, color: CGColor(red: 0.14, green: 0.15, blue: 0.18, alpha: 1))
            ctx.setFillColor(CGColor(red: 0.06, green: 0.08, blue: 0.14, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: cx - r * 0.62, y: cy - r * 0.58, width: r * 1.24, height: r * 1.24))
            ctx.setStrokeColor(CGColor(red: 0.42, green: 0.50, blue: 0.64, alpha: 0.9))
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: CGRect(x: cx - r * 0.62, y: cy - r * 0.58, width: r * 1.24, height: r * 1.24))
        case "notes":
            fillRoundedRect(in: ctx, rect: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height * 0.28), radius: radius * 0.6, color: CGColor(red: 1.0, green: 0.80, blue: 0.16, alpha: 1))
            ctx.setStrokeColor(CGColor(red: 0.78, green: 0.80, blue: 0.82, alpha: 1))
            ctx.setLineWidth(1.0)
            for j in 0..<3 {
                let ly = rect.minY + rect.height * (0.45 + CGFloat(j) * 0.18)
                ctx.move(to: CGPoint(x: rect.minX + 6, y: ly))
                ctx.addLine(to: CGPoint(x: rect.maxX - 6, y: ly))
            }
            ctx.strokePath()
        case "weather":
            ctx.setFillColor(CGColor(red: 1.0, green: 0.82, blue: 0.12, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: cx - r * 0.95, y: cy - r * 0.95, width: r * 1.2, height: r * 1.2))
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.94))
            fillRoundedRect(in: ctx, rect: CGRect(x: cx - r * 0.7, y: cy - r * 0.15, width: r * 1.75, height: r * 0.95), radius: r * 0.45, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.94))
        default:
            let glyphColor = circular
                ? CGColor(red: 0.16, green: 0.46, blue: 0.96, alpha: 0.95)
                : CGColor(red: 1, green: 1, blue: 1, alpha: 0.94)
            ctx.setFillColor(glyphColor)
            ctx.fillEllipse(in: CGRect(x: cx - r * 0.68, y: cy - r * 0.68, width: r * 1.36, height: r * 1.36))
            if kind == "maps" || kind == "safari" {
                ctx.setFillColor(CGColor(red: 0.98, green: 0.30, blue: 0.26, alpha: 0.95))
                ctx.fillEllipse(in: CGRect(x: cx - r * 0.30, y: cy - r * 0.30, width: r * 0.60, height: r * 0.60))
            }
        }
    }

    // MARK: - 可选诊断网格模式（非默认）

    private static func drawDiagnosticGrid(
        in ctx: CGContext,
        width w: CGFloat,
        height h: CGFloat,
        state: ReplayVisualState,
        colorSpace: CGColorSpace
    ) {
        let colors = [
            CGColor(red: 0.06, green: 0.14, blue: 0.34, alpha: 1),
            CGColor(red: 0.03, green: 0.07, blue: 0.16, alpha: 1)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0, 1]) {
            ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: h), options: [])
        }
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.10))
        ctx.setLineWidth(1.5)
        for step in 1..<5 {
            let fx = w * CGFloat(step) / 5.0
            let fy = h * CGFloat(step) / 5.0
            ctx.move(to: CGPoint(x: fx, y: 0))
            ctx.addLine(to: CGPoint(x: fx, y: h))
            ctx.move(to: CGPoint(x: 0, y: fy))
            ctx.addLine(to: CGPoint(x: w, y: fy))
        }
        ctx.strokePath()
        drawText(state.title, in: ctx, at: CGPoint(x: 24, y: 36), fontSize: 18, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))
    }

    private static func fillRoundedRect(in ctx: CGContext, rect: CGRect, radius: CGFloat, color: CGColor) {
        let r = min(radius, min(rect.width, rect.height) * 0.5)
        let path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(color)
        ctx.fillPath()
    }

    private static func strokeRoundedRect(in ctx: CGContext, rect: CGRect, radius: CGFloat, color: CGColor, lineWidth: CGFloat) {
        let r = min(radius, min(rect.width, rect.height) * 0.5)
        let path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        ctx.addPath(path)
        ctx.setStrokeColor(color)
        ctx.setLineWidth(lineWidth)
        ctx.strokePath()
    }

    private static func fillGradientRoundedRect(
        in ctx: CGContext,
        rect: CGRect,
        radius: CGFloat,
        top: CGColor,
        bottom: CGColor,
        colorSpace: CGColorSpace
    ) {
        let r = min(radius, min(rect.width, rect.height) * 0.5)
        let path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        if let grad = CGGradient(colorsSpace: colorSpace, colors: [top, bottom] as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: rect.midX, y: rect.minY), end: CGPoint(x: rect.midX, y: rect.maxY), options: [])
        }
        ctx.restoreGState()
    }

    private static func drawText(
        _ text: String,
        in ctx: CGContext,
        at topLeft: CGPoint,
        fontSize: CGFloat,
        color: CGColor
    ) {
        let font = CTFontCreateWithName("PingFangSC-Semibold" as CFString, fontSize, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)

        ctx.saveGState()
        ctx.translateBy(x: topLeft.x, y: topLeft.y + fontSize)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private static func drawCenteredText(
        _ text: String,
        in ctx: CGContext,
        center: CGPoint,
        fontSize: CGFloat,
        color: CGColor
    ) {
        let font = CTFontCreateWithName("PingFangSC-Semibold" as CFString, fontSize, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        let bounds = CTLineGetBoundsWithOptions(line, [])

        ctx.saveGState()
        ctx.translateBy(x: center.x - bounds.width * 0.5, y: center.y + bounds.height * 0.34)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
