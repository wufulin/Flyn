import CoreGraphics
import CoreText
import CoreVideo
import DeviceCore
import Foundation

/// 生成确定性测试与本地回放 CVPixelBuffer（BGRA），包含动态帧序号、色块、四角标靶与触控回显圈。
public enum SyntheticFrameGenerator {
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
            isFrozenDisconnected: Bool = false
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
        }
    }

    private static let accentPalettes: [(top: (CGFloat, CGFloat, CGFloat), bottom: (CGFloat, CGFloat, CGFloat), badge: (CGFloat, CGFloat, CGFloat))] = [
        ((0.06, 0.14, 0.34), (0.03, 0.07, 0.16), (0.09, 0.56, 0.98)),
        ((0.10, 0.24, 0.28), (0.04, 0.10, 0.14), (0.14, 0.78, 0.62)),
        ((0.23, 0.13, 0.32), (0.09, 0.06, 0.15), (0.64, 0.44, 0.98)),
        ((0.28, 0.15, 0.12), (0.11, 0.06, 0.06), (0.96, 0.52, 0.25)),
        ((0.08, 0.20, 0.20), (0.03, 0.09, 0.11), (0.20, 0.76, 0.86)),
        ((0.18, 0.18, 0.26), (0.08, 0.09, 0.14), (0.36, 0.66, 0.98))
    ]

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
        let palette = accentPalettes[abs(state.accentIndex) % accentPalettes.count]

        // 1. 渐变背景。
        let gradientColors = [
            CGColor(red: palette.top.0, green: palette.top.1, blue: palette.top.2, alpha: 1),
            CGColor(red: palette.bottom.0, green: palette.bottom.1, blue: palette.bottom.2, alpha: 1)
        ] as CFArray
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: gradientColors, locations: [0, 1]) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: 0, y: h),
                options: []
            )
        }

        // 2. 5×5 标定网格（对应验收口径的 5×5 点击精度网格）。
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.08))
        ctx.setLineWidth(max(1, w / 360))
        for step in 1..<5 {
            let fx = w * CGFloat(step) / 5.0
            let fy = h * CGFloat(step) / 5.0
            ctx.move(to: CGPoint(x: fx, y: 0))
            ctx.addLine(to: CGPoint(x: fx, y: h))
            ctx.move(to: CGPoint(x: 0, y: fy))
            ctx.addLine(to: CGPoint(x: w, y: fy))
        }
        ctx.strokePath()

        // 3. 四角与中心准星（直观校验四角、中心与方向旋转）。
        let markerRadius = max(8, min(w, h) * 0.028)
        let edgeInset = markerRadius * 1.9
        let corners: [(CGPoint, CGColor)] = [
            (CGPoint(x: edgeInset, y: edgeInset), CGColor(red: 0.25, green: 0.85, blue: 0.55, alpha: 0.95)),
            (CGPoint(x: w - edgeInset, y: edgeInset), CGColor(red: 0.22, green: 0.72, blue: 1.0, alpha: 0.95)),
            (CGPoint(x: edgeInset, y: h - edgeInset), CGColor(red: 1.0, green: 0.74, blue: 0.22, alpha: 0.95)),
            (CGPoint(x: w - edgeInset, y: h - edgeInset), CGColor(red: 0.98, green: 0.36, blue: 0.45, alpha: 0.95)),
            (CGPoint(x: w * 0.5, y: h * 0.5), CGColor(red: 1, green: 1, blue: 1, alpha: 0.85))
        ]
        for (center, color) in corners {
            ctx.setStrokeColor(color)
            ctx.setLineWidth(max(2, w / 220))
            ctx.strokeEllipse(in: CGRect(
                x: center.x - markerRadius,
                y: center.y - markerRadius,
                width: markerRadius * 2,
                height: markerRadius * 2
            ))
            ctx.move(to: CGPoint(x: center.x - markerRadius * 1.4, y: center.y))
            ctx.addLine(to: CGPoint(x: center.x + markerRadius * 1.4, y: center.y))
            ctx.move(to: CGPoint(x: center.x, y: center.y - markerRadius * 1.4))
            ctx.addLine(to: CGPoint(x: center.x, y: center.y + markerRadius * 1.4))
            ctx.strokePath()
        }

        // 4. 顶部状态栏与动态色条（用于检验帧持续刷新与色彩范围）。
        let topBarY = h * 0.10
        let cardMargin = w * 0.08
        let cardW = w - cardMargin * 2
        let cardH = h * 0.20
        let cardRect = CGRect(x: cardMargin, y: topBarY, width: cardW, height: cardH)
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: w * 0.04, cornerHeight: w * 0.04, transform: nil)
        ctx.addPath(cardPath)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.11))
        ctx.fillPath()
        ctx.addPath(cardPath)
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.22))
        ctx.setLineWidth(max(1, w / 360))
        ctx.strokePath()

        // 动态进度扫描条（每帧移动）。
        let sweepProgress = CGFloat(state.frameIndex % 120) / 120.0
        let barRect = CGRect(
            x: cardMargin + cardW * 0.07,
            y: cardRect.maxY - cardH * 0.22,
            width: cardW * 0.86,
            height: max(6, h * 0.008)
        )
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
        ctx.fill(barRect)
        ctx.setFillColor(CGColor(red: palette.badge.0, green: palette.badge.1, blue: palette.badge.2, alpha: 0.95))
        ctx.fill(CGRect(x: barRect.minX, y: barRect.minY, width: barRect.width * sweepProgress, height: barRect.height))

        // 绘制标题与帧信息文本。
        drawText(
            state.title,
            in: ctx,
            at: CGPoint(x: cardMargin + cardW * 0.07, y: cardRect.minY + cardH * 0.18),
            fontSize: max(16, w * 0.056),
            color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.96)
        )
        drawText(
            "\(state.subtitle) · \(width)×\(height)",
            in: ctx,
            at: CGPoint(x: cardMargin + cardW * 0.07, y: cardRect.minY + cardH * 0.44),
            fontSize: max(12, w * 0.036),
            color: CGColor(red: 0.82, green: 0.90, blue: 1.0, alpha: 0.86)
        )
        let watermarkPrefix = state.watermarkID.isEmpty ? "" : "[\(state.watermarkID)] "
        let modeBadge: String
        if state.isFrozenDisconnected {
            modeBadge = "\(watermarkPrefix)连接中断 · 已冻结 · 代次 #\(state.sessionGeneration)"
        } else if state.isViewOnly {
            modeBadge = "\(watermarkPrefix)仅投屏 · 只读锁 · 计数 0 · 帧 #\(state.frameIndex)"
        } else {
            modeBadge = "\(watermarkPrefix)计数 \(state.tapCount) · 代次 #\(state.sessionGeneration) · 帧 #\(state.frameIndex)"
        }
        drawText(
            modeBadge,
            in: ctx,
            at: CGPoint(x: cardMargin + cardW * 0.07, y: cardRect.minY + cardH * 0.64),
            fontSize: max(12, w * 0.034),
            color: state.isFrozenDisconnected
                ? CGColor(red: 1.0, green: 0.42, blue: 0.42, alpha: 0.98)
                : (state.isViewOnly
                    ? CGColor(red: 1.0, green: 0.78, blue: 0.34, alpha: 0.95)
                    : CGColor(red: 0.45, green: 0.86, blue: 1.0, alpha: 0.95))
        )

        // 4b. 独立动态标靶（按 watermark 区分轨道与相位，用于直观验证多路独立刷新）。
        let orbitCenter = CGPoint(x: w * 0.5, y: h * 0.58)
        let orbitRX = w * 0.24
        let orbitRY = h * 0.10
        let phaseOffset: Double = state.watermarkID == "WM-B" ? 2.1 : (state.watermarkID == "WM-C" ? 4.2 : 0.0)
        let angle = Double(state.frameIndex % 180) * (2.0 * Double.pi / 180.0) + phaseOffset
        let targetX = orbitCenter.x + CGFloat(cos(angle)) * orbitRX
        let targetY = orbitCenter.y + CGFloat(sin(angle)) * orbitRY
        let targetR = max(12, min(w, h) * 0.032)
        ctx.setStrokeColor(CGColor(red: palette.badge.0, green: palette.badge.1, blue: palette.badge.2, alpha: 0.92))
        ctx.setLineWidth(max(2, w / 210))
        ctx.strokeEllipse(in: CGRect(x: targetX - targetR, y: targetY - targetR, width: targetR * 2, height: targetR * 2))
        ctx.move(to: CGPoint(x: targetX - targetR * 1.4, y: targetY))
        ctx.addLine(to: CGPoint(x: targetX + targetR * 1.4, y: targetY))
        ctx.move(to: CGPoint(x: targetX, y: targetY - targetR * 1.4))
        ctx.addLine(to: CGPoint(x: targetX, y: targetY + targetR * 1.4))
        ctx.strokePath()

        // 5. 触控回显圈（直接按协议坐标绘制在真实画面上，验证坐标映射精度）。
        let echoRadius = max(14, min(w, h) * 0.038)
        for (index, echo) in state.echoes.suffix(6).enumerated() {
            let alpha = CGFloat(index + 1) / CGFloat(min(state.echoes.count, 6) + 1)
            let cx = CGFloat(echo.protocolPoint.u) * w
            let cy = CGFloat(echo.protocolPoint.v) * h
            ctx.setFillColor(CGColor(red: 0.14, green: 0.56, blue: 1.0, alpha: 0.28 * alpha))
            ctx.fillEllipse(in: CGRect(
                x: cx - echoRadius,
                y: cy - echoRadius,
                width: echoRadius * 2,
                height: echoRadius * 2
            ))
            ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.92 * alpha))
            ctx.setLineWidth(max(2, w / 220))
            ctx.strokeEllipse(in: CGRect(
                x: cx - echoRadius,
                y: cy - echoRadius,
                width: echoRadius * 2,
                height: echoRadius * 2
            ))
        }

        if let latest = state.echoes.last {
            drawText(
                "最近回显：\(latest.label) (\(latest.videoPixel.x), \(latest.videoPixel.y))",
                in: ctx,
                at: CGPoint(x: cardMargin, y: h * 0.86),
                fontSize: max(12, w * 0.034),
                color: CGColor(red: 0.72, green: 0.96, blue: 0.80, alpha: 0.95)
            )
        }

        return pixelBuffer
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
        // CoreText 自身使用正向 Y 轴，在翻转后的上下文中局部翻回即可保持文字正向。
        ctx.translateBy(x: topLeft.x, y: topLeft.y + fontSize)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
