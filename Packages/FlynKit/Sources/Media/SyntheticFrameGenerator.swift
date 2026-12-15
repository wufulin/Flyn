import CoreGraphics
import CoreText
import CoreVideo
import DeviceCore
import Foundation
import ImageIO

/// 生成确定性离线回放与测试 CVPixelBuffer（BGRA）：
/// - 默认 `.realisticPhone` 模式：复用原型同源壁纸与风景素材（`walls.webp`、`travel.webp`），
///   按 390 pt 原型逻辑坐标系精细绘制每台手机可见应用图标、小组件、搜索栏与相册工具栏（0 圆点/靶心退化），
///   包含平滑动态指针/帧变化与真实触控回显涟漪；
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
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)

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

    // MARK: - 默认正常手机界面渲染（对齐原型 phones.js / apps.js 与用户原图）

    private static func drawRealisticPhone(
        in ctx: CGContext,
        width w: CGFloat,
        height h: CGFloat,
        state: ReplayVisualState,
        colorSpace: CGColorSpace
    ) {
        // 统一使用原型 390 pt 逻辑宽度等比缩放，确保各机型纵横比自然无拉伸。
        let scale = w / 390.0
        let logicalW: CGFloat = 390.0
        let logicalH = h / max(0.001, scale)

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
                fillRoundedRect(in: ctx, rect: pillRect, radius: pillH * 0.5, color: CGColor(red: 0.06, green: 0.10, blue: 0.18, alpha: 0.82))
                drawCenteredText(
                    "点按 #\(state.tapCount) · (\(latest.videoPixel.x), \(latest.videoPixel.y))",
                    in: ctx,
                    center: CGPoint(x: pillRect.midX, y: pillRect.midY),
                    fontSize: max(12, pillH * 0.44),
                    color: CGColor(red: 0.94, green: 0.98, blue: 1.0, alpha: 0.98)
                )
            }
        }

        // 模拟掉线冻结态：半透明磨砂提示卡片。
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

    // MARK: - 1. iPhone 15 Pro 主屏幕（对齐原型 4+4+4+2 四排网格 + 搜索胶囊 + 4 图标 Dock）

    private static func drawIPhoneHomeScreen(
        in ctx: CGContext,
        w: CGFloat,
        h: CGFloat,
        state: ReplayVisualState,
        colorSpace: CGColorSpace
    ) {
        drawWallpaperSlice(in: ctx, sheet: AssetCache.wallsImage, cols: 3, rows: 1, index: 0, dest: CGRect(x: 0, y: 0, width: w, height: h), fallbackTop: (0.04, 0.20, 0.68), fallbackBottom: (0.02, 0.06, 0.32), colorSpace: colorSpace)

        let k = h / 844.0
        drawStatusBar(in: ctx, w: w, isIOS: true, lightContent: true, frameIndex: state.frameIndex)

        // 天气小组件（原型 phones.js:152-155）
        let weatherRect = CGRect(x: 24, y: 83 * k, width: 160, height: 160 * k)
        fillGradientRoundedRect(
            in: ctx,
            rect: weatherRect,
            radius: 29,
            top: CGColor(red: 0.27, green: 0.50, blue: 0.76, alpha: 0.90),
            bottom: CGColor(red: 0.33, green: 0.51, blue: 0.74, alpha: 0.93),
            colorSpace: colorSpace
        )
        strokeRoundedRect(in: ctx, rect: weatherRect, radius: 29, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.31), lineWidth: 1)
        drawText("北京市", in: ctx, at: CGPoint(x: 42, y: 98 * k), fontSize: 16, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.98))
        // 定位小箭头
        ctx.saveGState()
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))
        ctx.move(to: CGPoint(x: 97, y: 109 * k))
        ctx.addLine(to: CGPoint(x: 108, y: 104 * k))
        ctx.addLine(to: CGPoint(x: 103, y: 115 * k))
        ctx.addLine(to: CGPoint(x: 102, y: 110 * k))
        ctx.closePath()
        ctx.fillPath()
        ctx.restoreGState()
        drawText("6°", in: ctx, at: CGPoint(x: 40, y: 121 * k), fontSize: 43, color: CGColor(red: 1, green: 1, blue: 1, alpha: 1.0), weight: "PingFangSC-Regular")
        drawSun(in: ctx, center: CGPoint(x: 53, y: 192 * k), radius: 8, rays: true)
        drawText("最高 9°   最低 -1°", in: ctx, at: CGPoint(x: 42, y: 211 * k), fontSize: 13.2, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.94))

        // 日历小组件（原型 phones.js:156-157）
        let calRect = CGRect(x: 206, y: 83 * k, width: 160, height: 160 * k)
        fillRoundedRect(in: ctx, rect: calRect, radius: 29, color: CGColor(red: 0.99, green: 0.99, blue: 1.0, alpha: 0.98))
        drawText("周一", in: ctx, at: CGPoint(x: 225, y: 100 * k), fontSize: 16, color: CGColor(red: 0.93, green: 0.24, blue: 0.27, alpha: 1.0))
        drawText("14", in: ctx, at: CGPoint(x: 223, y: 123 * k), fontSize: 46, color: CGColor(red: 0.08, green: 0.09, blue: 0.10, alpha: 1.0), weight: "PingFangSC-Regular")
        drawText("2026 年 12 月", in: ctx, at: CGPoint(x: 225, y: 201 * k), fontSize: 15.5, color: CGColor(red: 0.41, green: 0.41, blue: 0.44, alpha: 1.0), weight: "PingFangSC-Regular")

        drawCenteredText("天气", in: ctx, center: CGPoint(x: 104, y: 260 * k), fontSize: 13.2, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
        drawCenteredText("日历", in: ctx, center: CGPoint(x: 286, y: 260 * k), fontSize: 13.2, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))

        // 4+4+4+2 四排完整应用网格（严格对齐原型 phones.js:160）
        let appSpecs: [(label: String, kind: AppIconKind)] = [
            ("视频", .video), ("照片", .photos), ("相机", .camera), ("邮件", .mail),
            ("时钟", .clock), ("地图", .maps), ("天气", .weather), ("备忘录", .notes),
            ("文件", .files), ("播客", .podcast), ("计算器", .calc), ("健康", .health),
            ("日历", .calendar), ("设置", .settings)
        ]

        let iconSize: CGFloat = (k < 0.9 ? 52 : 60)
        for (i, app) in appSpecs.enumerated() {
            let cx = 57 + CGFloat(i % 4) * 92
            let cy = 320 * k + CGFloat(i / 4) * 97 * k
            let rect = CGRect(x: cx - iconSize * 0.5, y: cy - iconSize * 0.5, width: iconSize, height: iconSize)
            drawAppIcon(in: ctx, rect: rect, kind: app.kind, style: .iOS, frameIndex: state.frameIndex, colorSpace: colorSpace)
            drawCenteredText(app.label, in: ctx, center: CGPoint(x: cx, y: cy + iconSize * 0.5 + 14), fontSize: 13, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
        }

        // 搜索胶囊（带放大镜图标，原型 phones.js:161）
        let searchRect = CGRect(x: 157, y: 682 * k, width: 76, height: 30)
        fillRoundedRect(in: ctx, rect: searchRect, radius: 15, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.22))
        drawMagnifierGlyph(in: ctx, center: CGPoint(x: 177, y: searchRect.midY), size: 12, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.95), lineWidth: 2.0)
        drawCenteredText("搜索", in: ctx, center: CGPoint(x: 204, y: searchRect.midY), fontSize: 13, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))

        // 底部 Dock（电话 / Safari 指南针 / 信息 / 音乐，原型 phones.js:162-163）
        let dockRect = CGRect(x: 14, y: h - 114, width: 362, height: 98)
        fillRoundedRect(in: ctx, rect: dockRect, radius: 34, color: CGColor(red: 0.96, green: 0.97, blue: 1.0, alpha: 0.32))
        strokeRoundedRect(in: ctx, rect: dockRect, radius: 34, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.18), lineWidth: 1)
        let dockKinds: [AppIconKind] = [.phone, .safari, .messages, .music]
        let dockIconSize: CGFloat = 61
        for (i, kind) in dockKinds.enumerated() {
            let cx = 59 + CGFloat(i) * 91
            let cy = h - 65
            let rect = CGRect(x: cx - dockIconSize * 0.5, y: cy - dockIconSize * 0.5, width: dockIconSize, height: dockIconSize)
            drawAppIcon(in: ctx, rect: rect, kind: kind, style: .iOS, frameIndex: state.frameIndex, colorSpace: colorSpace)
        }

        // Home Indicator
        fillRoundedRect(in: ctx, rect: CGRect(x: 128, y: h - 15, width: 134, height: 5.3), radius: 2.65, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.93))
    }

    // MARK: - 2. Pixel 9 Pro 主屏幕（对齐原型 phones.js:175-180 + 右侧麦克风与 Lens 搜索栏）

    private static func drawPixelHomeScreen(
        in ctx: CGContext,
        w: CGFloat,
        h: CGFloat,
        state: ReplayVisualState,
        colorSpace: CGColorSpace
    ) {
        drawWallpaperSlice(in: ctx, sheet: AssetCache.wallsImage, cols: 3, rows: 1, index: 1, dest: CGRect(x: 0, y: 0, width: w, height: h), fallbackTop: (0.96, 0.76, 0.68), fallbackBottom: (0.82, 0.50, 0.36), colorSpace: colorSpace)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.12))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        drawStatusBar(in: ctx, w: w, isIOS: false, lightContent: false, frameIndex: state.frameIndex)

        // 顶部日期与晴间多云天气（原型 phones.js:175）
        let ink = CGColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 0.96)
        drawText("12月14日周一", in: ctx, at: CGPoint(x: 30, y: 98), fontSize: 21, color: ink)
        drawSun(in: ctx, center: CGPoint(x: 41, y: 145), radius: 10, rays: false)
        drawCloud(in: ctx, center: CGPoint(x: 45, y: 152), scale: 0.65)
        drawText("8°C", in: ctx, at: CGPoint(x: 66, y: 137), fontSize: 18, color: ink)

        // Pixel 花瓣大时钟（实时走动秒针，原型 phones.js:176）
        drawPixelScallopedClock(in: ctx, center: CGPoint(x: 195, y: 305), radius: 108, frameIndex: state.frameIndex)

        // 第 1 排圆形图标（地图 / 邮件 / 相册 / 音乐，原型 phones.js:177）
        let row1: [(String, AppIconKind)] = [("地图", .maps), ("邮件", .mail), ("相册", .photos), ("音乐", .music)]
        let iconSize: CGFloat = 59
        let y1 = h - 273
        for (i, item) in row1.enumerated() {
            let cx = 57 + CGFloat(i) * 92
            let rect = CGRect(x: cx - iconSize * 0.5, y: y1 - iconSize * 0.5, width: iconSize, height: iconSize)
            drawAppIcon(in: ctx, rect: rect, kind: item.1, style: .pixelFlat, frameIndex: state.frameIndex, colorSpace: colorSpace)
            drawCenteredText(item.0, in: ctx, center: CGPoint(x: cx, y: y1 + iconSize * 0.5 + 14), fontSize: 13.2, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
        }

        // 第 2 排底栏圆形图标（电话 / 信息 / Chrome / 相机，原型 phones.js:178）
        let row2: [AppIconKind] = [.phone, .messages, .chrome, .camera]
        let y2 = h - 159
        for (i, kind) in row2.enumerated() {
            let cx = 57 + CGFloat(i) * 92
            let rect = CGRect(x: cx - iconSize * 0.5, y: y2 - iconSize * 0.5, width: iconSize, height: iconSize)
            drawAppIcon(in: ctx, rect: rect, kind: kind, style: .pixelFlat, frameIndex: state.frameIndex, colorSpace: colorSpace)
        }

        // 底部白色搜索栏：左侧搜索/G + 右侧四色麦克风 + Google Lens 相机（原型 phones.js:143-147）
        drawAndroidSearchBar(in: ctx, rect: CGRect(x: 27, y: h - 99, width: 336, height: 52))

        // 手势条
        fillRoundedRect(in: ctx, rect: CGRect(x: 146, y: h - 15, width: 98, height: 4), radius: 2, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.93))
    }

    // MARK: - 3. iPhone Air 照片查看页（仅投屏 C：630×1368 原型比例，分享 / 心形收藏 / 信息 i / 四宫格）

    private static func drawIPhonePhotosScreen(
        in ctx: CGContext,
        w: CGFloat,
        h: CGFloat,
        state: ReplayVisualState,
        colorSpace: CGColorSpace
    ) {
        ctx.setFillColor(CGColor(red: 0.98, green: 0.98, blue: 0.99, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        drawStatusBar(in: ctx, w: w, isIOS: true, lightContent: false, frameIndex: state.frameIndex)

        let blue = CGColor(red: 0.024, green: 0.475, blue: 1.0, alpha: 1.0)
        let ink = CGColor(red: 0.08, green: 0.085, blue: 0.10, alpha: 1.0)

        // 顶部导航栏（对齐原型 apps.js:22-24）
        drawCenteredText("托斯卡纳", in: ctx, center: CGPoint(x: 195, y: 76), fontSize: 17, color: ink)
        drawCenteredText("6月22日  16:28", in: ctx, center: CGPoint(x: 195, y: 98), fontSize: 13, color: CGColor(red: 0.25, green: 0.26, blue: 0.30, alpha: 1.0), weight: "PingFangSC-Regular")

        // 左上返回箭头
        ctx.setStrokeColor(blue)
        ctx.setLineWidth(2.4)
        ctx.move(to: CGPoint(x: 29, y: 76))
        ctx.addLine(to: CGPoint(x: 19, y: 85))
        ctx.addLine(to: CGPoint(x: 29, y: 94))
        ctx.strokePath()

        // 右上实况/刷新圆钮（原型 apps.js:24）
        let rightCenter = CGPoint(x: 357, y: 85)
        ctx.setFillColor(CGColor(red: 0.91, green: 0.93, blue: 0.96, alpha: 1.0))
        ctx.fillEllipse(in: CGRect(x: rightCenter.x - 16, y: rightCenter.y - 16, width: 32, height: 32))
        drawRefreshGlyph(in: ctx, center: rightCenter, radius: 7.5, color: blue)

        // 主风景照片区域（原型 apps.js:19, 25：y=121 .. H-151）
        let stripTop = h - 151
        let photoRect = CGRect(x: 0, y: 121, width: w, height: max(180, stripTop - 121))
        drawWallpaperSlice(in: ctx, sheet: AssetCache.travelImage, cols: 2, rows: 2, index: 0, dest: photoRect, fallbackTop: (0.20, 0.58, 0.92), fallbackBottom: (0.48, 0.66, 0.22), colorSpace: colorSpace)

        // 底部 7 格缩略图胶片条（中间第 3 格略高并带蓝色高亮框，原型 apps.js:26-29）
        for j in 0..<7 {
            let k = (4 + j - 3) % 4
            let x = 4 + CGFloat(j) * 55
            let isCenter = (j == 3)
            let rect = CGRect(x: x, y: stripTop + (isCenter ? 5 : 10), width: 51, height: isCenter ? 60 : 50)
            ctx.saveGState()
            let clipPath = CGPath(roundedRect: rect, cornerWidth: 5, cornerHeight: 5, transform: nil)
            ctx.addPath(clipPath)
            ctx.clip()
            drawWallpaperSlice(in: ctx, sheet: AssetCache.travelImage, cols: 2, rows: 2, index: k, dest: rect, fallbackTop: (0.25, 0.55, 0.85), fallbackBottom: (0.40, 0.62, 0.25), colorSpace: colorSpace)
            ctx.restoreGState()
            if isCenter {
                strokeRoundedRect(in: ctx, rect: CGRect(x: x - 2, y: stripTop + 3, width: 55, height: 64), radius: 7, color: blue, lineWidth: 2.0)
            }
        }

        // 极细平滑帧运动进度指示（位于底栏上方极克制处，保证逐帧真实像素变化用于可诊断回放）
        let progress = CGFloat(state.frameIndex % 180) / 180.0
        let barY = stripTop + 72
        fillRoundedRect(in: ctx, rect: CGRect(x: 155, y: barY, width: 80, height: 2.2), radius: 1.1, color: CGColor(red: 0.86, green: 0.88, blue: 0.92, alpha: 0.85))
        fillRoundedRect(in: ctx, rect: CGRect(x: 155, y: barY, width: max(6, 80 * progress), height: 2.2), radius: 1.1, color: CGColor(red: 0.024, green: 0.475, blue: 1.0, alpha: 0.55))

        // 底部四枚清晰工具栏图标：分享 / 心形收藏 / 信息 i / 四宫格（原型 apps.js:31-33）
        let iconY = h - 50
        let centers: [CGFloat] = [43, 144, 245, 346]

        // 0: 分享（方框 + 向上箭头）
        let shareX = centers[0]
        ctx.setStrokeColor(blue)
        ctx.setLineWidth(1.8)
        ctx.move(to: CGPoint(x: shareX - 4, y: iconY - 4))
        ctx.addLine(to: CGPoint(x: shareX - 9, y: iconY - 4))
        ctx.addLine(to: CGPoint(x: shareX - 9, y: iconY + 11))
        ctx.addLine(to: CGPoint(x: shareX + 9, y: iconY + 11))
        ctx.addLine(to: CGPoint(x: shareX + 9, y: iconY - 4))
        ctx.addLine(to: CGPoint(x: shareX + 4, y: iconY - 4))
        ctx.strokePath()
        ctx.move(to: CGPoint(x: shareX, y: iconY + 3))
        ctx.addLine(to: CGPoint(x: shareX, y: iconY - 12))
        ctx.strokePath()
        ctx.move(to: CGPoint(x: shareX - 4.5, y: iconY - 7.5))
        ctx.addLine(to: CGPoint(x: shareX, y: iconY - 12.5))
        ctx.addLine(to: CGPoint(x: shareX + 4.5, y: iconY - 7.5))
        ctx.strokePath()

        // 1: 心形收藏（彻底替换空心圆！）
        drawHeartPath(in: ctx, center: CGPoint(x: centers[1], y: iconY + 1), size: 22, fill: nil, stroke: blue, lineWidth: 1.8)

        // 2: 信息 i（圆圈 + i）
        let infoX = centers[2]
        ctx.setStrokeColor(blue)
        ctx.setLineWidth(1.7)
        ctx.strokeEllipse(in: CGRect(x: infoX - 10, y: iconY - 10, width: 20, height: 20))
        ctx.setFillColor(blue)
        ctx.fillEllipse(in: CGRect(x: infoX - 1.3, y: iconY - 6.2, width: 2.6, height: 2.6))
        ctx.setLineWidth(1.9)
        ctx.move(to: CGPoint(x: infoX, y: iconY - 1.5))
        ctx.addLine(to: CGPoint(x: infoX, y: iconY + 5.5))
        ctx.strokePath()

        // 3: 四宫格（4 个圆角小方块）
        let gridX = centers[3]
        for gx in [-1, 1] {
            for gy in [-1, 1] {
                let r = CGRect(
                    x: gridX + (gx < 0 ? -9.5 : 1.5),
                    y: iconY + (gy < 0 ? -9.5 : 1.5),
                    width: 8,
                    height: 8
                )
                strokeRoundedRect(in: ctx, rect: r, radius: 1.8, color: blue, lineWidth: 1.7)
            }
        }

        // Home Indicator
        fillRoundedRect(in: ctx, rect: CGRect(x: 128, y: h - 15, width: 134, height: 5.3), radius: 2.65, color: CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 0.92))
    }

    // MARK: - 4. Galaxy S25 主屏幕（支持 4 屏演示）

    private static func drawGalaxyHomeScreen(
        in ctx: CGContext,
        w: CGFloat,
        h: CGFloat,
        state: ReplayVisualState,
        colorSpace: CGColorSpace
    ) {
        drawWallpaperSlice(in: ctx, sheet: AssetCache.wallsImage, cols: 3, rows: 1, index: 2, dest: CGRect(x: 0, y: 0, width: w, height: h), fallbackTop: (0.64, 0.88, 0.80), fallbackBottom: (0.34, 0.72, 0.62), colorSpace: colorSpace)
        drawStatusBar(in: ctx, w: w, isIOS: false, lightContent: false, frameIndex: state.frameIndex)

        let cardRect = CGRect(x: 26, y: 94, width: 189, height: 153)
        fillGradientRoundedRect(in: ctx, rect: cardRect, radius: 25, top: CGColor(red: 0.13, green: 0.45, blue: 0.74, alpha: 0.93), bottom: CGColor(red: 0.22, green: 0.55, blue: 0.77, alpha: 0.91), colorSpace: colorSpace)
        drawSun(in: ctx, center: CGPoint(x: 63, y: 133), radius: 14, rays: false)
        drawCloud(in: ctx, center: CGPoint(x: 68, y: 144), scale: 0.98)
        drawText("8°", in: ctx, at: CGPoint(x: 98, y: 112), fontSize: 37, color: CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        drawText("北京市", in: ctx, at: CGPoint(x: 47, y: 168), fontSize: 16, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.98))
        drawText("晴间多云", in: ctx, at: CGPoint(x: 47, y: 192), fontSize: 14, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.92))
        drawText("最高 9°   最低 -1°", in: ctx, at: CGPoint(x: 47, y: 215), fontSize: 13.5, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.88))

        drawAndroidSearchBar(in: ctx, rect: CGRect(x: 21, y: h - 380, width: 348, height: 52))

        let iconSize: CGFloat = 59
        let ink = CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 0.94)
        for (i, item) in [("音乐", AppIconKind.music), ("相册", .photos), ("地图", .maps), ("设置", .settings)].enumerated() {
            let cx = 57 + CGFloat(i) * 92
            let cy = h - 259
            drawAppIcon(in: ctx, rect: CGRect(x: cx - iconSize * 0.5, y: cy - iconSize * 0.5, width: iconSize, height: iconSize), kind: item.1, style: .galaxy, frameIndex: state.frameIndex, colorSpace: colorSpace)
            drawCenteredText(item.0, in: ctx, center: CGPoint(x: cx, y: cy + iconSize * 0.5 + 14), fontSize: 13.2, color: ink)
        }
        for (i, kind) in [AppIconKind.phone, .messages, .chrome, .camera].enumerated() {
            let cx = 57 + CGFloat(i) * 92
            let cy = h - 107
            drawAppIcon(in: ctx, rect: CGRect(x: cx - iconSize * 0.5, y: cy - iconSize * 0.5, width: iconSize, height: iconSize), kind: kind, style: .galaxy, frameIndex: state.frameIndex, colorSpace: colorSpace)
        }
    }

    // MARK: - 精细应用图标绘制（零圆点/零靶心退化，全部 17 枚图标各自独立可辨）

    private enum AppIconStyle {
        case iOS
        case pixelFlat
        case galaxy
    }

    private enum AppIconKind {
        case video
        case photos
        case camera
        case mail
        case clock
        case maps
        case weather
        case notes
        case files
        case podcast
        case calc
        case health
        case calendar
        case settings
        case phone
        case safari
        case chrome
        case messages
        case music
    }

    private static func iconGradientColors(for kind: AppIconKind, style: AppIconStyle) -> ((CGFloat, CGFloat, CGFloat), (CGFloat, CGFloat, CGFloat)) {
        if style == .pixelFlat {
            return ((1.0, 1.0, 1.0), (0.98, 0.98, 0.99))
        }
        switch kind {
        case .video: return ((0.35, 0.97, 0.51), (0.00, 0.74, 0.16))
        case .photos:
            if style == .galaxy { return ((0.99, 0.39, 0.46), (0.88, 0.00, 0.33)) }
            return ((1.00, 1.00, 1.00), (0.97, 0.97, 0.98))
        case .camera: return ((0.93, 0.93, 0.94), (0.61, 0.61, 0.62))
        case .mail: return ((0.00, 0.44, 0.99), (0.29, 0.81, 1.00))
        case .clock: return ((0.09, 0.10, 0.11), (0.02, 0.02, 0.03))
        case .maps: return ((1.00, 1.00, 1.00), (0.96, 0.96, 0.97))
        case .weather: return ((0.00, 0.47, 0.99), (0.36, 0.79, 1.00))
        case .notes: return ((1.00, 1.00, 1.00), (0.95, 0.95, 0.94))
        case .files: return ((1.00, 1.00, 1.00), (0.93, 0.96, 1.00))
        case .podcast: return ((0.93, 0.45, 0.98), (0.58, 0.17, 0.84))
        case .calc: return ((0.33, 0.33, 0.35), (0.08, 0.08, 0.09))
        case .health: return ((1.00, 1.00, 1.00), (0.99, 0.99, 1.00))
        case .calendar: return ((1.00, 1.00, 1.00), (0.96, 0.96, 0.96))
        case .settings: return ((0.85, 0.85, 0.87), (0.60, 0.60, 0.63))
        case .phone: return ((0.34, 0.95, 0.48), (0.00, 0.74, 0.16))
        case .safari: return ((1.00, 1.00, 1.00), (0.97, 0.98, 1.00))
        case .chrome: return ((1.00, 1.00, 1.00), (0.98, 0.98, 0.99))
        case .messages: return ((0.40, 0.97, 0.50), (0.00, 0.77, 0.14))
        case .music: return ((1.00, 0.40, 0.46), (0.98, 0.08, 0.25))
        }
    }

    private static func drawAppIcon(
        in ctx: CGContext,
        rect: CGRect,
        kind: AppIconKind,
        style: AppIconStyle,
        frameIndex: UInt64,
        colorSpace: CGColorSpace
    ) {
        let isCircular = (style == .pixelFlat)
        let isAndroid = (style != .iOS)
        let radius = isCircular ? rect.width * 0.5 : rect.width * 0.233
        let (top, bottom) = iconGradientColors(for: kind, style: style)

        // 背景与柔和阴影
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 5, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.18))
        fillGradientRoundedRect(
            in: ctx,
            rect: rect,
            radius: radius,
            top: CGColor(red: top.0, green: top.1, blue: top.2, alpha: 1),
            bottom: CGColor(red: bottom.0, green: bottom.1, blue: bottom.2, alpha: 1),
            colorSpace: colorSpace
        )
        ctx.restoreGState()

        // 在标准化 60×60 中心坐标 (-30...30) 内绘制，严格对应 phones.js:90-135
        ctx.saveGState()
        let clipPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.addPath(clipPath)
        ctx.clip()
        strokeRoundedRect(in: ctx, rect: rect, radius: radius, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.26), lineWidth: 1.2)

        ctx.translateBy(x: rect.midX, y: rect.midY)
        let s = rect.width / 60.0
        ctx.scaleBy(x: s, y: s)

        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let ink = CGColor(red: 0.08, green: 0.085, blue: 0.10, alpha: 1)

        switch kind {
        case .video:
            // FaceTime / 视频白色摄像机
            fillRoundedRect(in: ctx, rect: CGRect(x: -21, y: -13.5, width: 30, height: 27), radius: 6.5, color: white)
            ctx.setFillColor(white)
            ctx.move(to: CGPoint(x: 11.5, y: -6.5))
            ctx.addLine(to: CGPoint(x: 21.5, y: -13))
            ctx.addLine(to: CGPoint(x: 21.5, y: 13))
            ctx.addLine(to: CGPoint(x: 11.5, y: 6.5))
            ctx.closePath()
            ctx.fillPath()

        case .photos:
            if style == .pixelFlat {
                // Google Photos 四色风车（phones.js:98）
                let cols: [(CGFloat, CGFloat, CGFloat)] = [
                    (0.984, 0.737, 0.016), // 黄
                    (0.918, 0.263, 0.208), // 红
                    (0.259, 0.522, 0.957), // 蓝
                    (0.204, 0.659, 0.325)  // 绿
                ]
                for (i, c) in cols.enumerated() {
                    ctx.saveGState()
                    ctx.rotate(by: CGFloat(i) * .pi * 0.5)
                    ctx.setFillColor(CGColor(red: c.0, green: c.1, blue: c.2, alpha: 1))
                    ctx.addArc(center: CGPoint(x: -10, y: 0), radius: 10, startAngle: .pi, endAngle: 2 * .pi, clockwise: false)
                    ctx.closePath()
                    ctx.fillPath()
                    ctx.restoreGState()
                }
            } else if style == .galaxy {
                for i in 0..<6 {
                    ctx.saveGState()
                    ctx.rotate(by: CGFloat(i) * .pi / 3.0)
                    fillRoundedRect(in: ctx, rect: CGRect(x: -5, y: -22, width: 10, height: 18), radius: 5, color: white)
                    ctx.restoreGState()
                }
                ctx.setFillColor(white)
                ctx.fillEllipse(in: CGRect(x: -3, y: -3, width: 6, height: 6))
            } else {
                // iOS 照片 8 瓣彩虹花（phones.js:101）
                let petals: [(CGFloat, CGFloat, CGFloat)] = [
                    (1.00, 0.59, 0.09), (1.00, 0.77, 0.02), (0.56, 0.79, 0.20), (0.10, 0.75, 0.54),
                    (0.20, 0.55, 0.97), (0.44, 0.35, 0.82), (0.93, 0.28, 0.54), (0.98, 0.29, 0.23)
                ]
                for (i, c) in petals.enumerated() {
                    ctx.saveGState()
                    ctx.rotate(by: CGFloat(i) * (2.0 * .pi / 8.0))
                    fillRoundedRect(in: ctx, rect: CGRect(x: -6.5, y: -25, width: 13, height: 22), radius: 6.5, color: CGColor(red: c.0, green: c.1, blue: c.2, alpha: 0.88))
                    ctx.restoreGState()
                }
            }

        case .camera:
            // 相机机身 + 顶盖 + 镜头 + 反光 + 闪光灯（phones.js:105）
            fillRoundedRect(in: ctx, rect: CGRect(x: -22, y: -14, width: 44, height: 31), radius: 7, color: CGColor(red: 0.13, green: 0.14, blue: 0.16, alpha: 1))
            fillRoundedRect(in: ctx, rect: CGRect(x: -11, y: -19, width: 22, height: 10), radius: 3, color: CGColor(red: 0.13, green: 0.14, blue: 0.16, alpha: 1))
            ctx.setFillColor(CGColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: -13, y: -12, width: 26, height: 26))
            ctx.setStrokeColor(CGColor(red: 0.35, green: 0.36, blue: 0.40, alpha: 1))
            ctx.setLineWidth(2)
            ctx.strokeEllipse(in: CGRect(x: -13, y: -12, width: 26, height: 26))
            ctx.setFillColor(CGColor(red: 0.14, green: 0.20, blue: 0.33, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: -6, y: -5, width: 12, height: 12))
            ctx.setFillColor(CGColor(red: 0.52, green: 0.62, blue: 0.80, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: -4, y: -4.5, width: 4, height: 4))
            ctx.setFillColor(CGColor(red: 0.96, green: 0.83, blue: 0.59, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: 14, y: -10, width: 4, height: 4))

        case .mail:
            if isAndroid {
                // Gmail 四色 M 信封（phones.js:117）
                ctx.setLineWidth(5.5)
                ctx.setStrokeColor(CGColor(red: 0.21, green: 0.49, blue: 0.94, alpha: 1)) // 蓝左柱
                ctx.move(to: CGPoint(x: -18, y: -5)); ctx.addLine(to: CGPoint(x: -18, y: 13)); ctx.strokePath()
                ctx.setStrokeColor(CGColor(red: 0.13, green: 0.69, blue: 0.41, alpha: 1)) // 绿右柱
                ctx.move(to: CGPoint(x: 18, y: -5)); ctx.addLine(to: CGPoint(x: 18, y: 13)); ctx.strokePath()
                ctx.setStrokeColor(CGColor(red: 1.00, green: 0.73, blue: 0.09, alpha: 1)) // 黄右上
                ctx.move(to: CGPoint(x: 18, y: -12)); ctx.addLine(to: CGPoint(x: 18, y: -4)); ctx.strokePath()
                ctx.setStrokeColor(CGColor(red: 0.93, green: 0.30, blue: 0.26, alpha: 1)) // 红 V
                ctx.move(to: CGPoint(x: -18, y: -12))
                ctx.addLine(to: CGPoint(x: 0, y: 2))
                ctx.addLine(to: CGPoint(x: 18, y: -12))
                ctx.strokePath()
            } else {
                // iOS 邮件白色信封（phones.js:118）
                fillRoundedRect(in: ctx, rect: CGRect(x: -22, y: -15, width: 44, height: 30), radius: 4, color: white)
                let envBlue = CGColor(red: 0.15, green: 0.56, blue: 1.0, alpha: 1)
                ctx.setStrokeColor(envBlue)
                ctx.setLineWidth(1.6)
                ctx.move(to: CGPoint(x: -21, y: -12))
                ctx.addLine(to: CGPoint(x: 0, y: 3.5))
                ctx.addLine(to: CGPoint(x: 21, y: -12))
                ctx.strokePath()
                ctx.move(to: CGPoint(x: -21, y: 13)); ctx.addLine(to: CGPoint(x: -7, y: -1)); ctx.strokePath()
                ctx.move(to: CGPoint(x: 21, y: 13)); ctx.addLine(to: CGPoint(x: 7, y: -1)); ctx.strokePath()
            }

        case .clock:
            // iOS 时钟白色表盘 + 12 刻度 + 时/分/动态秒针（phones.js:75-87）
            ctx.setFillColor(white)
            ctx.fillEllipse(in: CGRect(x: -26, y: -26, width: 52, height: 52))
            ctx.setStrokeColor(CGColor(red: 0.20, green: 0.22, blue: 0.26, alpha: 0.85))
            ctx.setLineWidth(1.4)
            for i in 0..<12 {
                let a = CGFloat(i) * (2.0 * .pi / 12.0)
                ctx.move(to: CGPoint(x: sin(a) * 19, y: -cos(a) * 19))
                ctx.addLine(to: CGPoint(x: sin(a) * 23, y: -cos(a) * 23))
            }
            ctx.strokePath()
            ctx.setStrokeColor(ink)
            ctx.setLineWidth(2.6)
            ctx.move(to: .zero); ctx.addLine(to: CGPoint(x: -11, y: -5)); ctx.strokePath()
            ctx.setLineWidth(2.0)
            ctx.move(to: .zero); ctx.addLine(to: CGPoint(x: -16, y: 8)); ctx.strokePath()
            let secA = CGFloat(frameIndex % 180) * (2.0 * .pi / 180.0)
            ctx.setStrokeColor(CGColor(red: 0.96, green: 0.36, blue: 0.14, alpha: 1))
            ctx.setLineWidth(1.2)
            ctx.move(to: .zero); ctx.addLine(to: CGPoint(x: sin(secA) * 20, y: -cos(secA) * 20)); ctx.strokePath()
            ctx.setFillColor(ink)
            ctx.fillEllipse(in: CGRect(x: -2.5, y: -2.5, width: 5, height: 5))

        case .maps:
            if isAndroid {
                // Google Maps 四色图钉（phones.js:119）
                ctx.saveGState()
                let pinPath = CGMutablePath()
                pinPath.move(to: CGPoint(x: 0, y: 21))
                pinPath.addQuadCurve(to: CGPoint(x: -16, y: -6), control: CGPoint(x: -16, y: 2))
                pinPath.addArc(center: CGPoint(x: 0, y: -6), radius: 16, startAngle: .pi, endAngle: 0, clockwise: false)
                pinPath.addQuadCurve(to: CGPoint(x: 0, y: 21), control: CGPoint(x: 16, y: 2))
                pinPath.closeSubpath()
                ctx.addPath(pinPath)
                ctx.clip()
                // 四色分区
                ctx.setFillColor(CGColor(red: 0.12, green: 0.71, blue: 0.44, alpha: 1)) // 绿底
                ctx.fill(CGRect(x: -20, y: -24, width: 40, height: 48))
                ctx.setFillColor(CGColor(red: 0.94, green: 0.27, blue: 0.22, alpha: 1)) // 红左上
                ctx.fill(CGRect(x: -20, y: -24, width: 22, height: 18))
                ctx.setFillColor(CGColor(red: 0.21, green: 0.48, blue: 0.95, alpha: 1)) // 蓝右上
                ctx.fill(CGRect(x: 0, y: -24, width: 20, height: 18))
                ctx.setFillColor(CGColor(red: 1.00, green: 0.77, blue: 0.20, alpha: 1)) // 黄中带
                ctx.move(to: CGPoint(x: -16, y: 4))
                ctx.addLine(to: CGPoint(x: 16, y: -14))
                ctx.addLine(to: CGPoint(x: 20, y: -4))
                ctx.addLine(to: CGPoint(x: -6, y: 14))
                ctx.closePath()
                ctx.fillPath()
                ctx.restoreGState()
                ctx.setFillColor(white)
                ctx.fillEllipse(in: CGRect(x: -6, y: -12, width: 12, height: 12))
            } else {
                // Apple Maps 绿地/水系/道路 + 蓝色导航箭头徽章（phones.js:120）
                ctx.setFillColor(CGColor(red: 0.51, green: 0.87, blue: 0.38, alpha: 1))
                ctx.fill(CGRect(x: -30, y: -30, width: 33, height: 29))
                ctx.setFillColor(CGColor(red: 0.30, green: 0.73, blue: 1.0, alpha: 1))
                ctx.fill(CGRect(x: 6, y: -30, width: 24, height: 30))
                ctx.setFillColor(CGColor(red: 0.93, green: 0.93, blue: 0.94, alpha: 1))
                ctx.fill(CGRect(x: -30, y: 4, width: 60, height: 26))
                ctx.setStrokeColor(CGColor(red: 1.0, green: 0.81, blue: 0.31, alpha: 1))
                ctx.setLineWidth(7)
                ctx.move(to: CGPoint(x: -30, y: -2)); ctx.addLine(to: CGPoint(x: 30, y: -2)); ctx.strokePath()
                ctx.setStrokeColor(CGColor(red: 0.20, green: 0.54, blue: 0.98, alpha: 1))
                ctx.setLineWidth(8)
                ctx.move(to: CGPoint(x: 2, y: -30)); ctx.addLine(to: CGPoint(x: 2, y: 30)); ctx.strokePath()
                // 蓝色圆形导航箭头
                ctx.setFillColor(CGColor(red: 0.04, green: 0.48, blue: 0.99, alpha: 1))
                ctx.fillEllipse(in: CGRect(x: -15, y: -10, width: 32, height: 32))
                ctx.setStrokeColor(white)
                ctx.setLineWidth(2)
                ctx.strokeEllipse(in: CGRect(x: -15, y: -10, width: 32, height: 32))
                ctx.setFillColor(white)
                ctx.move(to: CGPoint(x: 1, y: -5))
                ctx.addLine(to: CGPoint(x: 9.5, y: 15))
                ctx.addLine(to: CGPoint(x: 1, y: 10.5))
                ctx.addLine(to: CGPoint(x: -7.5, y: 15))
                ctx.closePath()
                ctx.fillPath()
            }

        case .weather:
            drawSun(in: ctx, center: CGPoint(x: -7, y: -6), radius: 12, rays: false)
            drawCloud(in: ctx, center: CGPoint(x: 4, y: 4), scale: 1.1)

        case .notes:
            // 黄顶横线记事本（phones.js:125）
            ctx.setFillColor(CGColor(red: 1.0, green: 0.81, blue: 0.15, alpha: 1))
            ctx.fill(CGRect(x: -30, y: -30, width: 60, height: 18))
            ctx.setStrokeColor(CGColor(red: 0.80, green: 0.81, blue: 0.82, alpha: 1))
            ctx.setLineWidth(1.0)
            for i in 0..<4 {
                let ly = -4 + CGFloat(i) * 9
                ctx.move(to: CGPoint(x: -30, y: ly)); ctx.addLine(to: CGPoint(x: 30, y: ly))
            }
            ctx.strokePath()

        case .files:
            // 蓝色文件夹（phones.js:134）
            fillRoundedRect(in: ctx, rect: CGRect(x: -21, y: -17, width: 19, height: 11), radius: 4, color: CGColor(red: 0.26, green: 0.67, blue: 0.99, alpha: 1))
            fillRoundedRect(in: ctx, rect: CGRect(x: -21, y: -13, width: 42, height: 30), radius: 5, color: CGColor(red: 0.26, green: 0.67, blue: 0.99, alpha: 1))
            fillGradientRoundedRect(in: ctx, rect: CGRect(x: -21, y: -8, width: 42, height: 25), radius: 4.5, top: CGColor(red: 0.51, green: 0.82, blue: 1.0, alpha: 1), bottom: CGColor(red: 0.12, green: 0.53, blue: 0.95, alpha: 1), colorSpace: colorSpace)

        case .podcast:
            // 紫色播客双声波圆环 + 话筒立柱（phones.js:107）
            ctx.setStrokeColor(white)
            ctx.setLineWidth(3.0)
            ctx.strokeEllipse(in: CGRect(x: -21, y: -21, width: 42, height: 42))
            ctx.setLineWidth(2.6)
            ctx.strokeEllipse(in: CGRect(x: -14, y: -14, width: 28, height: 28))
            // 紫底遮挡底部环并绘白色人形柱
            fillRoundedRect(in: ctx, rect: CGRect(x: -8, y: 2, width: 16, height: 24), radius: 7, color: CGColor(red: 0.70, green: 0.22, blue: 0.87, alpha: 1))
            ctx.setFillColor(white)
            ctx.fillEllipse(in: CGRect(x: -5.5, y: -9.5, width: 11, height: 11))
            fillRoundedRect(in: ctx, rect: CGRect(x: -5, y: 4, width: 10, height: 18), radius: 5, color: white)

        case .calc:
            // 计算器四键网格（+ − × =，右下橙色，phones.js:126）
            let syms = ["+", "−", "×", "="]
            for j in 0..<4 {
                let bx = CGFloat(j % 2) * 24 - 12
                let by = CGFloat(j / 2) * 24 - 12
                let col = (j == 3)
                    ? CGColor(red: 1.0, green: 0.58, blue: 0.0, alpha: 1)
                    : CGColor(red: 0.40, green: 0.40, blue: 0.42, alpha: 1)
                ctx.setFillColor(col)
                ctx.fillEllipse(in: CGRect(x: bx - 10, y: by - 10, width: 20, height: 20))
                drawCenteredText(syms[j], in: ctx, center: CGPoint(x: bx, y: by), fontSize: 15, color: white)
            }

        case .health:
            // 健康右上角鲜红实心心形（phones.js:123）
            drawHeartPath(in: ctx, center: CGPoint(x: 9, y: -7), size: 28, fill: CGColor(red: 0.98, green: 0.15, blue: 0.34, alpha: 1), stroke: nil, lineWidth: 0)

        case .calendar:
            // 日历图标（红字 周一 + 大号 14，phones.js:124）
            drawCenteredText("周一", in: ctx, center: CGPoint(x: 0, y: -15), fontSize: 11, color: CGColor(red: 0.98, green: 0.25, blue: 0.24, alpha: 1))
            drawCenteredText("14", in: ctx, center: CGPoint(x: 0, y: 8), fontSize: 32, color: ink, weight: "PingFangSC-Regular")

        case .settings:
            if isAndroid {
                drawGearGlyph(in: ctx, center: .zero, outerR: 21, innerR: 15, holeR: 7, teeth: 8, fill: CGColor(red: 0.41, green: 0.45, blue: 0.56, alpha: 1), holeFill: white)
            } else {
                // iOS 精密齿轮（phones.js:112-115）
                ctx.setFillColor(CGColor(red: 0.17, green: 0.17, blue: 0.19, alpha: 1))
                ctx.fillEllipse(in: CGRect(x: -25, y: -25, width: 50, height: 50))
                ctx.setStrokeColor(CGColor(red: 0.84, green: 0.84, blue: 0.86, alpha: 1))
                ctx.setLineWidth(1.4)
                for i in 0..<24 {
                    let a = CGFloat(i) * (2.0 * .pi / 24.0)
                    ctx.move(to: CGPoint(x: sin(a) * 18.5, y: -cos(a) * 18.5))
                    ctx.addLine(to: CGPoint(x: sin(a) * 23.5, y: -cos(a) * 23.5))
                }
                ctx.strokePath()
                ctx.setStrokeColor(CGColor(red: 0.67, green: 0.67, blue: 0.70, alpha: 1))
                ctx.setLineWidth(3.6)
                ctx.strokeEllipse(in: CGRect(x: -15, y: -15, width: 30, height: 30))
                for i in 0..<3 {
                    let a = CGFloat(i) * (2.0 * .pi / 3.0)
                    ctx.move(to: .zero)
                    ctx.addLine(to: CGPoint(x: sin(a) * 14, y: -cos(a) * 14))
                }
                ctx.strokePath()
                ctx.setFillColor(CGColor(red: 0.16, green: 0.16, blue: 0.18, alpha: 1))
                ctx.fillEllipse(in: CGRect(x: -7, y: -7, width: 14, height: 14))
                ctx.setStrokeColor(CGColor(red: 0.76, green: 0.76, blue: 0.78, alpha: 1))
                ctx.setLineWidth(2.6)
                ctx.strokeEllipse(in: CGRect(x: -7, y: -7, width: 14, height: 14))
            }

        case .phone:
            // 电话听筒（phones.js:103）
            let fg = (style == .pixelFlat) ? CGColor(red: 0.16, green: 0.46, blue: 0.97, alpha: 1) : white
            drawPhoneHandsetGlyph(in: ctx, color: fg)

        case .messages:
            // 对话气泡（phones.js:104）
            let fg = (style == .pixelFlat) ? CGColor(red: 0.19, green: 0.50, blue: 1.0, alpha: 1) : white
            ctx.setFillColor(fg)
            ctx.fillEllipse(in: CGRect(x: -20, y: -17, width: 40, height: 32))
            ctx.move(to: CGPoint(x: -12, y: 11))
            ctx.addLine(to: CGPoint(x: -20, y: 19))
            ctx.addLine(to: CGPoint(x: -5, y: 14))
            ctx.closePath()
            ctx.fillPath()
            if isAndroid {
                let dotCol = (style == .pixelFlat) ? white : CGColor(red: 0.04, green: 0.48, blue: 1.0, alpha: 1)
                ctx.setFillColor(dotCol)
                for j in -1...1 {
                    ctx.fillEllipse(in: CGRect(x: CGFloat(j) * 8 - 2.3, y: -3.3, width: 4.6, height: 4.6))
                }
            }

        case .safari:
            // Safari 蓝色指南针表盘 + 刻度 + 红白菱形指针（phones.js:129-131）
            fillGradientRoundedRect(
                in: ctx,
                rect: CGRect(x: -25, y: -25, width: 50, height: 50),
                radius: 25,
                top: CGColor(red: 0.22, green: 0.83, blue: 0.98, alpha: 1),
                bottom: CGColor(red: 0.02, green: 0.36, blue: 0.93, alpha: 1),
                colorSpace: colorSpace
            )
            ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.90))
            ctx.setLineWidth(1.0)
            for i in 0..<24 {
                let a = CGFloat(i) * (2.0 * .pi / 24.0)
                let inner: CGFloat = (i % 2 == 0) ? 19.0 : 21.0
                ctx.move(to: CGPoint(x: sin(a) * inner, y: -cos(a) * inner))
                ctx.addLine(to: CGPoint(x: sin(a) * 23.5, y: -cos(a) * 23.5))
            }
            ctx.strokePath()
            // 红色北针 + 白色南针
            ctx.setFillColor(CGColor(red: 1.0, green: 0.21, blue: 0.27, alpha: 1))
            ctx.move(to: CGPoint(x: 16, y: -16))
            ctx.addLine(to: CGPoint(x: 3.5, y: 3.5))
            ctx.addLine(to: CGPoint(x: -3.5, y: -3.5))
            ctx.closePath()
            ctx.fillPath()
            ctx.setFillColor(white)
            ctx.move(to: CGPoint(x: -16, y: 16))
            ctx.addLine(to: CGPoint(x: 3.5, y: 3.5))
            ctx.addLine(to: CGPoint(x: -3.5, y: -3.5))
            ctx.closePath()
            ctx.fillPath()

        case .chrome:
            // Chrome 三色轮（红/黄/绿）+ 蓝色中心圆（phones.js:133）
            ctx.saveGState()
            let wheelClip = CGPath(ellipseIn: CGRect(x: -23, y: -23, width: 46, height: 46), transform: nil)
            ctx.addPath(wheelClip)
            ctx.clip()
            let segColors: [(CGFloat, CGFloat, CGFloat)] = [
                (0.91, 0.29, 0.25), // 红（顶部）
                (0.99, 0.79, 0.10), // 黄（右下）
                (0.13, 0.66, 0.40)  // 绿（左下）
            ]
            for i in 0..<3 {
                let startA = -CGFloat.pi * 5.0 / 6.0 + CGFloat(i) * (2.0 * .pi / 3.0)
                let endA = startA + (2.0 * .pi / 3.0)
                ctx.setFillColor(CGColor(red: segColors[i].0, green: segColors[i].1, blue: segColors[i].2, alpha: 1))
                ctx.move(to: .zero)
                ctx.addArc(center: .zero, radius: 26, startAngle: startA, endAngle: endA, clockwise: false)
                ctx.closePath()
                ctx.fillPath()
            }
            ctx.restoreGState()
            ctx.setFillColor(white)
            ctx.fillEllipse(in: CGRect(x: -11.5, y: -11.5, width: 23, height: 23))
            ctx.setFillColor(CGColor(red: 0.13, green: 0.52, blue: 0.99, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: -9, y: -9, width: 18, height: 18))

        case .music:
            // 音乐双音符（phones.js:122）
            if style == .pixelFlat {
                // YouTube/Pixel 音乐红底白播放圆或粉红双音符
                ctx.setFillColor(CGColor(red: 0.93, green: 0.20, blue: 0.34, alpha: 1))
                ctx.fillEllipse(in: CGRect(x: -24, y: -24, width: 48, height: 48))
                drawMusicNoteGlyph(in: ctx, color: white)
            } else {
                drawMusicNoteGlyph(in: ctx, color: white)
            }
        }

        ctx.restoreGState()
    }

    // MARK: - 专用矢量图标基元

    private static func drawSun(in ctx: CGContext, center: CGPoint, radius: CGFloat, rays: Bool) {
        if rays {
            ctx.setStrokeColor(CGColor(red: 1.0, green: 0.79, blue: 0.13, alpha: 1))
            ctx.setLineWidth(2.4)
            for i in 0..<8 {
                let a = CGFloat(i) * (2.0 * .pi / 8.0)
                ctx.move(to: CGPoint(x: center.x + cos(a) * radius * 1.34, y: center.y + sin(a) * radius * 1.34))
                ctx.addLine(to: CGPoint(x: center.x + cos(a) * radius * 1.72, y: center.y + sin(a) * radius * 1.72))
            }
            ctx.strokePath()
        }
        ctx.setFillColor(CGColor(red: 1.0, green: 0.81, blue: 0.09, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    }

    private static func drawCloud(in ctx: CGContext, center: CGPoint, scale: CGFloat) {
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y)
        ctx.scaleBy(x: scale, y: scale)
        let w = CGColor(red: 1, green: 1, blue: 1, alpha: 0.97)
        ctx.setFillColor(w)
        ctx.fillEllipse(in: CGRect(x: -10, y: -13, width: 20, height: 20))
        ctx.fillEllipse(in: CGRect(x: -16.8, y: -5.8, width: 13.6, height: 13.6))
        ctx.fillEllipse(in: CGRect(x: 1.2, y: -7.8, width: 15.6, height: 15.6))
        fillRoundedRect(in: ctx, rect: CGRect(x: -10, y: -2, width: 20, height: 9.8), radius: 4, color: w)
        ctx.restoreGState()
    }

    private static func drawHeartPath(in ctx: CGContext, center: CGPoint, size: CGFloat, fill: CGColor?, stroke: CGColor?, lineWidth: CGFloat) {
        let s = size / 24.0
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y)
        ctx.scaleBy(x: s, y: s)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: 9.5))
        path.addCurve(to: CGPoint(x: -11, y: -2.5), control1: CGPoint(x: -5.5, y: 5.5), control2: CGPoint(x: -11, y: 2.0))
        path.addCurve(to: CGPoint(x: -5.5, y: -9.0), control1: CGPoint(x: -11, y: -6.5), control2: CGPoint(x: -8.5, y: -9.0))
        path.addCurve(to: CGPoint(x: 0, y: -4.2), control1: CGPoint(x: -2.6, y: -9.0), control2: CGPoint(x: -0.8, y: -7.0))
        path.addCurve(to: CGPoint(x: 5.5, y: -9.0), control1: CGPoint(x: 0.8, y: -7.0), control2: CGPoint(x: 2.6, y: -9.0))
        path.addCurve(to: CGPoint(x: 11, y: -2.5), control1: CGPoint(x: 8.5, y: -9.0), control2: CGPoint(x: 11, y: -6.5))
        path.addCurve(to: CGPoint(x: 0, y: 9.5), control1: CGPoint(x: 11, y: 2.0), control2: CGPoint(x: 5.5, y: 5.5))
        path.closeSubpath()
        if let fill {
            ctx.addPath(path)
            ctx.setFillColor(fill)
            ctx.fillPath()
        }
        if let stroke {
            ctx.addPath(path)
            ctx.setStrokeColor(stroke)
            ctx.setLineWidth(lineWidth / max(0.2, s))
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private static func drawPhoneHandsetGlyph(in ctx: CGContext, color: CGColor) {
        ctx.saveGState()
        ctx.rotate(by: -.pi * 0.25)
        ctx.setFillColor(color)
        // 听筒弧形手柄 + 两端耳塞
        let path = CGMutablePath()
        path.move(to: CGPoint(x: -16, y: -5))
        path.addQuadCurve(to: CGPoint(x: 16, y: -5), control: CGPoint(x: 0, y: 12))
        path.addLine(to: CGPoint(x: 16, y: 3))
        path.addQuadCurve(to: CGPoint(x: -16, y: 3), control: CGPoint(x: 0, y: 19))
        path.closeSubpath()
        ctx.addPath(path)
        ctx.fillPath()
        fillRoundedRect(in: ctx, rect: CGRect(x: -19, y: -10, width: 9, height: 14), radius: 3.5, color: color)
        fillRoundedRect(in: ctx, rect: CGRect(x: 10, y: -10, width: 9, height: 14), radius: 3.5, color: color)
        ctx.restoreGState()
    }

    private static func drawMusicNoteGlyph(in ctx: CGContext, color: CGColor) {
        ctx.setFillColor(color)
        ctx.setStrokeColor(color)
        // 顶部斜连杠
        ctx.move(to: CGPoint(x: -6, y: -13))
        ctx.addLine(to: CGPoint(x: 14, y: -17))
        ctx.addLine(to: CGPoint(x: 14, y: -10))
        ctx.addLine(to: CGPoint(x: -6, y: -6))
        ctx.closePath()
        ctx.fillPath()
        // 左右音符杆
        ctx.setLineWidth(3.6)
        ctx.move(to: CGPoint(x: -4.5, y: -11)); ctx.addLine(to: CGPoint(x: -4.5, y: 12)); ctx.strokePath()
        ctx.move(to: CGPoint(x: 12.5, y: -15)); ctx.addLine(to: CGPoint(x: 12.5, y: 9)); ctx.strokePath()
        // 左右符头
        ctx.fillEllipse(in: CGRect(x: -15, y: 7, width: 12.5, height: 9.5))
        ctx.fillEllipse(in: CGRect(x: 2, y: 4, width: 12.5, height: 9.5))
    }

    private static func drawGearGlyph(in ctx: CGContext, center: CGPoint, outerR: CGFloat, innerR: CGFloat, holeR: CGFloat, teeth: Int, fill: CGColor, holeFill: CGColor) {
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y)
        ctx.setFillColor(fill)
        for i in 0..<teeth {
            ctx.saveGState()
            ctx.rotate(by: CGFloat(i) * (2.0 * .pi / CGFloat(teeth)))
            fillRoundedRect(in: ctx, rect: CGRect(x: -4, y: -outerR, width: 8, height: outerR * 2), radius: 2.5, color: fill)
            ctx.restoreGState()
        }
        ctx.fillEllipse(in: CGRect(x: -innerR, y: -innerR, width: innerR * 2, height: innerR * 2))
        ctx.setFillColor(holeFill)
        ctx.fillEllipse(in: CGRect(x: -holeR, y: -holeR, width: holeR * 2, height: holeR * 2))
        ctx.restoreGState()
    }

    private static func drawMagnifierGlyph(in ctx: CGContext, center: CGPoint, size: CGFloat, color: CGColor, lineWidth: CGFloat) {
        let r = size * 0.42
        ctx.setStrokeColor(color)
        ctx.setLineWidth(lineWidth)
        ctx.strokeEllipse(in: CGRect(x: center.x - r - 1, y: center.y - r - 1, width: r * 2, height: r * 2))
        ctx.move(to: CGPoint(x: center.x + r * 0.55, y: center.y + r * 0.55))
        ctx.addLine(to: CGPoint(x: center.x + size * 0.55, y: center.y + size * 0.55))
        ctx.strokePath()
    }

    private static func drawRefreshGlyph(in ctx: CGContext, center: CGPoint, radius: CGFloat, color: CGColor) {
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y)
        ctx.setStrokeColor(color)
        ctx.setLineWidth(1.9)
        ctx.addArc(center: .zero, radius: radius, startAngle: -.pi * 0.85, endAngle: .pi * 0.72, clockwise: false)
        ctx.strokePath()
        // 箭头
        ctx.move(to: CGPoint(x: -radius - 2.5, y: -3.5))
        ctx.addLine(to: CGPoint(x: -radius + 1.5, y: -5.5))
        ctx.addLine(to: CGPoint(x: -radius + 2.5, y: -1.0))
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// Android 搜索栏：左侧搜索放大镜 + 右侧四色麦克风 + 右侧 Google Lens 相机框（对齐原型 phones.js:143-147）
    private static func drawAndroidSearchBar(in ctx: CGContext, rect: CGRect) {
        fillRoundedRect(in: ctx, rect: rect, radius: rect.height * 0.5, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))

        // 左侧蓝色放大镜
        drawMagnifierGlyph(
            in: ctx,
            center: CGPoint(x: rect.minX + 27, y: rect.midY),
            size: 17,
            color: CGColor(red: 0.255, green: 0.50, blue: 0.99, alpha: 1),
            lineWidth: 2.6
        )

        // 右侧四色麦克风（x = maxX - 68）
        let micX = rect.maxX - 68
        let micY = rect.midY
        fillRoundedRect(in: ctx, rect: CGRect(x: micX - 4, y: micY - 12, width: 8, height: 15), radius: 4, color: CGColor(red: 0.255, green: 0.52, blue: 0.96, alpha: 1))
        ctx.setStrokeColor(CGColor(red: 0.92, green: 0.27, blue: 0.22, alpha: 1))
        ctx.setLineWidth(2.6)
        ctx.addArc(center: CGPoint(x: micX, y: micY - 1), radius: 8, startAngle: 0.15, endAngle: .pi - 0.15, clockwise: false)
        ctx.strokePath()
        ctx.setStrokeColor(CGColor(red: 0.13, green: 0.69, blue: 0.38, alpha: 1))
        ctx.setLineWidth(2.6)
        ctx.move(to: CGPoint(x: micX, y: micY + 7))
        ctx.addLine(to: CGPoint(x: micX, y: micY + 12))
        ctx.strokePath()

        // 右侧 Google Lens 相机图标（x = maxX - 30）
        let lensX = rect.maxX - 30
        let lensY = rect.midY
        let lensBlue = CGColor(red: 0.24, green: 0.51, blue: 0.98, alpha: 1)
        let lensRed = CGColor(red: 0.92, green: 0.27, blue: 0.22, alpha: 1)
        let lensYellow = CGColor(red: 0.98, green: 0.74, blue: 0.02, alpha: 1)
        let lensGreen = CGColor(red: 0.20, green: 0.68, blue: 0.36, alpha: 1)
        ctx.setLineWidth(2.3)
        // 左上黄角
        ctx.setStrokeColor(lensYellow)
        ctx.move(to: CGPoint(x: lensX - 9, y: lensY - 2))
        ctx.addLine(to: CGPoint(x: lensX - 9, y: lensY - 7))
        ctx.addLine(to: CGPoint(x: lensX - 4, y: lensY - 9))
        ctx.strokePath()
        // 右上红角
        ctx.setStrokeColor(lensRed)
        ctx.move(to: CGPoint(x: lensX + 4, y: lensY - 9))
        ctx.addLine(to: CGPoint(x: lensX + 9, y: lensY - 7))
        ctx.addLine(to: CGPoint(x: lensX + 9, y: lensY - 2))
        ctx.strokePath()
        // 左下蓝角
        ctx.setStrokeColor(lensBlue)
        ctx.move(to: CGPoint(x: lensX - 9, y: lensY + 2))
        ctx.addLine(to: CGPoint(x: lensX - 9, y: lensY + 7))
        ctx.addLine(to: CGPoint(x: lensX - 3, y: lensY + 9))
        ctx.strokePath()
        // 中心蓝圈 + 右下绿点
        ctx.setFillColor(lensBlue)
        ctx.fillEllipse(in: CGRect(x: lensX - 3.8, y: lensY - 3.8, width: 7.6, height: 7.6))
        ctx.setFillColor(lensGreen)
        ctx.fillEllipse(in: CGRect(x: lensX + 4.8, y: lensY + 4.8, width: 5.2, height: 5.2))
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
            : CGColor(red: 0.05, green: 0.05, blue: 0.07, alpha: 0.96)
        drawCenteredText("9:41", in: ctx, center: CGPoint(x: 61, y: 30), fontSize: 16.5, color: fg)

        if isIOS {
            let islandRect = CGRect(x: 136, y: 12, width: 118, height: 34)
            fillRoundedRect(in: ctx, rect: islandRect, radius: 17, color: CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            let pulse: CGFloat = 0.25 + 0.15 * CGFloat(sin(Double(frameIndex) * 0.12))
            ctx.setFillColor(CGColor(red: 0.12, green: 0.22, blue: 0.45, alpha: pulse))
            ctx.fillEllipse(in: CGRect(x: 230, y: 24, width: 10, height: 10))
        } else {
            ctx.setFillColor(CGColor(red: 0.04, green: 0.04, blue: 0.06, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: 186, y: 16, width: 18, height: 18))
        }

        // 信号格 + Wi-Fi 弧 + 电池（对齐 phones.js:54-56）
        for i in 0..<4 {
            let barH: CGFloat = 6 + CGFloat(i) * 3
            fillRoundedRect(in: ctx, rect: CGRect(x: 290 + CGFloat(i) * 5, y: 36 - barH, width: 3.6, height: barH), radius: 1.4, color: fg)
        }
        ctx.setStrokeColor(fg)
        ctx.setLineWidth(1.9)
        for r in [4.5, 8.2] as [CGFloat] {
            ctx.addArc(center: CGPoint(x: 322, y: 34), radius: r, startAngle: -.pi * 0.78, endAngle: -.pi * 0.22, clockwise: false)
            ctx.strokePath()
        }
        ctx.setFillColor(fg)
        ctx.fillEllipse(in: CGRect(x: 320.5, y: 33, width: 3, height: 3))

        let batRect = CGRect(x: 337, y: 23, width: 24, height: 12.5)
        strokeRoundedRect(in: ctx, rect: batRect, radius: 3, color: fg, lineWidth: 1.1)
        fillRoundedRect(in: ctx, rect: CGRect(x: 339, y: 25, width: 18, height: 8.5), radius: 1.8, color: fg)
        fillRoundedRect(in: ctx, rect: CGRect(x: 362.5, y: 27, width: 2, height: 5), radius: 1, color: fg)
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

        ctx.setStrokeColor(CGColor(red: 0.80, green: 0.51, blue: 0.40, alpha: 0.85))
        ctx.setLineWidth(2.4)
        for i in 0..<12 {
            let a = CGFloat(i) * 2 * .pi / 12.0
            ctx.move(to: CGPoint(x: sin(a) * radius * 0.75, y: -cos(a) * radius * 0.75))
            ctx.addLine(to: CGPoint(x: sin(a) * radius * 0.84, y: -cos(a) * radius * 0.84))
        }
        ctx.strokePath()

        let handColor = CGColor(red: 0.35, green: 0.22, blue: 0.18, alpha: 1.0)
        ctx.setStrokeColor(handColor)
        ctx.setLineCap(.round)
        ctx.setLineWidth(7.0)
        ctx.move(to: .zero)
        ctx.addLine(to: CGPoint(x: -radius * 0.43, y: -radius * 0.17))
        ctx.strokePath()

        ctx.setLineWidth(6.0)
        ctx.move(to: .zero)
        ctx.addLine(to: CGPoint(x: -radius * 0.61, y: radius * 0.28))
        ctx.strokePath()

        // 平滑走动的秒针（客观验证 15fps 实时画面刷新）
        let secAngle = CGFloat(frameIndex % 180) * (2.0 * .pi / 180.0)
        ctx.setStrokeColor(CGColor(red: 0.93, green: 0.36, blue: 0.14, alpha: 1.0))
        ctx.setLineWidth(2.0)
        ctx.move(to: .zero)
        ctx.addLine(to: CGPoint(x: sin(secAngle) * radius * 0.68, y: -cos(secAngle) * radius * 0.68))
        ctx.strokePath()

        ctx.setFillColor(handColor)
        ctx.fillEllipse(in: CGRect(x: -5, y: -5, width: 10, height: 10))
        ctx.setFillColor(CGColor(red: 1.0, green: 0.43, blue: 0.15, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: -2.5, y: -2.5, width: 5, height: 5))
        ctx.restoreGState()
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
        color: CGColor,
        weight: String = "PingFangSC-Semibold"
    ) {
        let font = CTFontCreateWithName(weight as CFString, fontSize, nil)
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
        color: CGColor,
        weight: String = "PingFangSC-Semibold"
    ) {
        let font = CTFontCreateWithName(weight as CFString, fontSize, nil)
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
