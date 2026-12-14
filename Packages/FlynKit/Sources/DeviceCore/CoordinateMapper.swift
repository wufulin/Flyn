import CoreGraphics
import Foundation

/// 视口几何描述：使用逻辑点（pt），不包含 Retina backingScaleFactor。
public struct SurfaceViewport: Sendable, Equatable {
    public let boundsSize: CGSize
    public let zoomScale: Double
    public let panOffset: CGPoint
    /// AppKit 默认坐标系原点在左下角（isFlipped == false）；若为 false，映射前先统一转为左上原点。
    public let isTopLeftOrigin: Bool

    public init(
        boundsSize: CGSize,
        zoomScale: Double = 1.0,
        panOffset: CGPoint = .zero,
        isTopLeftOrigin: Bool = true
    ) {
        self.boundsSize = boundsSize
        self.zoomScale = zoomScale
        self.panOffset = panOffset
        self.isTopLeftOrigin = isTopLeftOrigin
    }
}

/// 坐标映射结果，同时提供协议归一化坐标与 Android 整数像素坐标。
public struct MappedCoordinate: Sendable, Equatable {
    /// 展示空间有效画面内的归一化坐标 (u, v) ∈ [0, 1)²。
    public let displayNormalized: NormalizedPoint
    /// 逆变换方向并还原已知裁剪后的协议空间归一化坐标 (u′, v′) ∈ [0, 1)²（供 iPhone Indigo HID 使用）。
    public let protocolNormalized: NormalizedPoint
    /// 源视频坐标系内的整数像素坐标（供 Android scrcpy 使用，已约束至 0...(W-1) × 0...(H-1)）。
    public let videoPixel: VideoPixelPoint
    /// 展示坐标系内扣除裁剪后的可见像素坐标（供精准模式放大镜标尺使用）。
    public let displayPixel: VideoPixelPoint

    public init(
        displayNormalized: NormalizedPoint,
        protocolNormalized: NormalizedPoint,
        videoPixel: VideoPixelPoint,
        displayPixel: VideoPixelPoint
    ) {
        self.displayNormalized = displayNormalized
        self.protocolNormalized = protocolNormalized
        self.videoPixel = videoPixel
        self.displayPixel = displayPixel
    }
}

/// 精准模式下的指针检查结果。
public struct PrecisionInspection: Sendable, Equatable {
    public let mapped: MappedCoordinate
    public let activeContentRect: CGRect
    public let pointerInTopLeftView: CGPoint
}

/// 全局唯一的坐标换算器（遵循 docs/macos-development-plan.md 第 4 节）。
public enum CoordinateMapper {

    /// 计算视频有效内容在未缩放、左上原点视口内的等比适配矩形（扣除窗口留白/黑边）。
    public static func fittedContentRect(
        in boundsSize: CGSize,
        frame: FrameSnapshot
    ) -> CGRect? {
        guard boundsSize.width > 0, boundsSize.height > 0, frame.isGeometryValidForInput else {
            return nil
        }
        let displaySize = frame.displayContentPixelSize
        let contentAspect = displaySize.aspectRatio
        guard contentAspect.isFinite, contentAspect > 0 else { return nil }

        let viewAspect = Double(boundsSize.width / boundsSize.height)
        let width: Double
        let height: Double
        if viewAspect > contentAspect {
            height = Double(boundsSize.height)
            width = height * contentAspect
        } else {
            width = Double(boundsSize.width)
            height = width / contentAspect
        }
        let minX = (Double(boundsSize.width) - width) * 0.5
        let minY = (Double(boundsSize.height) - height) * 0.5
        return CGRect(x: minX, y: minY, width: width, height: height)
    }

    /// 计算应用缩放和平移后的有效内容矩形（左上原点逻辑坐标）。
    public static func transformedContentRect(
        in viewport: SurfaceViewport,
        frame: FrameSnapshot
    ) -> CGRect? {
        guard viewport.zoomScale.isFinite, viewport.zoomScale > 0,
              let base = fittedContentRect(in: viewport.boundsSize, frame: frame) else {
            return nil
        }
        let centerX = Double(viewport.boundsSize.width) * 0.5
        let centerY = Double(viewport.boundsSize.height) * 0.5
        let scaledW = Double(base.width) * viewport.zoomScale
        let scaledH = Double(base.height) * viewport.zoomScale
        let minX = centerX + (Double(base.minX) - centerX) * viewport.zoomScale + Double(viewport.panOffset.x)
        let minY = centerY + (Double(base.minY) - centerY) * viewport.zoomScale + Double(viewport.panOffset.y)
        return CGRect(x: minX, y: minY, width: scaledW, height: scaledH)
    }

    /// 将视口局部点映射到协议归一化坐标与源视频整数像素坐标。
    /// 留白区、未知方向、无效裁剪或越界点一律返回错误。
    public static func map(
        viewPoint: CGPoint,
        viewport: SurfaceViewport,
        frame: FrameSnapshot
    ) -> Result<MappedCoordinate, InputRejectionReason> {
        guard frame.isGeometryValidForInput else {
            return .failure(.unknownGeometry)
        }
        guard viewport.boundsSize.width > 0, viewport.boundsSize.height > 0,
              viewport.zoomScale.isFinite, viewport.zoomScale > 0 else {
            return .failure(.unknownGeometry)
        }

        // 1. 统一左上原点（不乘 Retina backingScaleFactor）。
        let topLeftPoint = CGPoint(
            x: viewPoint.x,
            y: viewport.isTopLeftOrigin ? viewPoint.y : (viewport.boundsSize.height - viewPoint.y)
        )

        guard let contentRect = transformedContentRect(in: viewport, frame: frame),
              contentRect.width > 0, contentRect.height > 0 else {
            return .failure(.unknownGeometry)
        }

        // 2. 先在逻辑坐标空间严格校验 [minX, maxX) × [minY, maxY)，避免浮点除法把 maxX/maxY 舍入进 [0, 1)。
        guard Double(topLeftPoint.x) >= Double(contentRect.minX),
              Double(topLeftPoint.x) < Double(contentRect.maxX),
              Double(topLeftPoint.y) >= Double(contentRect.minY),
              Double(topLeftPoint.y) < Double(contentRect.maxY) else {
            return .failure(.outOfBounds)
        }

        // 3. 扣除留白与缩放平移，计算 [0, 1) 归一化坐标。
        let u = (Double(topLeftPoint.x) - Double(contentRect.minX)) / Double(contentRect.width)
        let v = (Double(topLeftPoint.y) - Double(contentRect.minY)) / Double(contentRect.height)

        let displayPoint = NormalizedPoint(u: u, v: v)
        guard displayPoint.isStrictlyInBounds else {
            return .failure(.outOfBounds)
        }

        // 3. 从展示方向逆变换到源协议方向，再还原已知有效画面裁剪。
        guard let protocolPoint = mapDisplayToProtocol(
            displayPoint: displayPoint,
            orientation: frame.orientation,
            activeCrop: frame.activeCrop
        ) else {
            return .failure(.unknownGeometry)
        }

        // 4. 换算整数像素，严格限制在 [0, width-1] × [0, height-1]。
        let videoPixel = toVideoPixel(protocolPoint: protocolPoint, sourceSize: frame.sourceSize)
        let displaySize = frame.displayContentPixelSize
        let displayPixel = toVideoPixel(protocolPoint: displayPoint, sourceSize: displaySize)

        return .success(
            MappedCoordinate(
                displayNormalized: displayPoint,
                protocolNormalized: protocolPoint,
                videoPixel: videoPixel,
                displayPixel: displayPixel
            )
        )
    }

    /// 供精准模式放大镜读取当前指针下的视频像素和有效矩形。
    public static func inspect(
        viewPoint: CGPoint,
        viewport: SurfaceViewport,
        frame: FrameSnapshot
    ) -> PrecisionInspection? {
        guard let contentRect = transformedContentRect(in: viewport, frame: frame),
              case .success(let mapped) = map(viewPoint: viewPoint, viewport: viewport, frame: frame) else {
            return nil
        }
        let topLeftPoint = CGPoint(
            x: viewPoint.x,
            y: viewport.isTopLeftOrigin ? viewPoint.y : (viewport.boundsSize.height - viewPoint.y)
        )
        return PrecisionInspection(
            mapped: mapped,
            activeContentRect: contentRect,
            pointerInTopLeftView: topLeftPoint
        )
    }

    /// 将展示方向的归一化坐标逆变换回原始视频帧方向，并还原 activeCrop。
    ///
    /// 约定（左上原点，display 由 source 顺时针旋转）：
    /// - portrait0 (0°):     u_src = u,       v_src = v
    /// - landscape90 (90°):  u_src = v,       v_src = 1 - u
    /// - portrait180 (180°): u_src = 1 - u,   v_src = 1 - v
    /// - landscape270 (270°):u_src = 1 - v,   v_src = u
    public static func mapDisplayToProtocol(
        displayPoint: NormalizedPoint,
        orientation: VideoOrientation,
        activeCrop: NormalizedRect
    ) -> NormalizedPoint? {
        guard displayPoint.isStrictlyInBounds, orientation.isKnown, activeCrop.isValid else {
            return nil
        }
        let u = displayPoint.u
        let v = displayPoint.v
        let rotatedU: Double
        let rotatedV: Double

        switch orientation {
        case .portrait0:
            rotatedU = u
            rotatedV = v
        case .landscape90:
            rotatedU = v
            rotatedV = clampUpperOpen(1.0 - u)
        case .portrait180:
            rotatedU = clampUpperOpen(1.0 - u)
            rotatedV = clampUpperOpen(1.0 - v)
        case .landscape270:
            rotatedU = clampUpperOpen(1.0 - v)
            rotatedV = u
        case .unknown:
            return nil
        }

        let restoredU = clampUpperOpen(activeCrop.x + rotatedU * activeCrop.width)
        let restoredV = clampUpperOpen(activeCrop.y + rotatedV * activeCrop.height)
        return NormalizedPoint(u: restoredU, v: restoredV)
    }

    /// 反向投影：将协议归一化坐标转为展示空间归一化坐标（用于在屏幕上叠加回显标记）。
    public static func mapProtocolToDisplay(
        protocolPoint: NormalizedPoint,
        orientation: VideoOrientation,
        activeCrop: NormalizedRect
    ) -> NormalizedPoint? {
        guard orientation.isKnown, activeCrop.isValid else { return nil }
        let cropU = (protocolPoint.u - activeCrop.x) / activeCrop.width
        let cropV = (protocolPoint.v - activeCrop.y) / activeCrop.height
        guard cropU >= 0, cropU <= 1, cropV >= 0, cropV <= 1 else { return nil }

        let u: Double
        let v: Double
        switch orientation {
        case .portrait0:
            u = cropU
            v = cropV
        case .landscape90:
            u = 1.0 - cropV
            v = cropU
        case .portrait180:
            u = 1.0 - cropU
            v = 1.0 - cropV
        case .landscape270:
            u = cropV
            v = 1.0 - cropU
        case .unknown:
            return nil
        }
        return NormalizedPoint(
            u: min(max(u, 0.0), 1.0 - Double.ulpOfOne),
            v: min(max(v, 0.0), 1.0 - Double.ulpOfOne)
        )
    }

    /// 按源视频尺寸换算整数像素，确保最远像素不超过 width - 1 和 height - 1。
    public static func toVideoPixel(
        protocolPoint: NormalizedPoint,
        sourceSize: PixelSize
    ) -> VideoPixelPoint {
        let clampedW = max(1, sourceSize.width)
        let clampedH = max(1, sourceSize.height)
        let rawX = Int(floor(protocolPoint.u * Double(clampedW)))
        let rawY = Int(floor(protocolPoint.v * Double(clampedH)))
        let x = min(max(rawX, 0), clampedW - 1)
        let y = min(max(rawY, 0), clampedH - 1)
        return VideoPixelPoint(x: x, y: y, videoWidth: clampedW, videoHeight: clampedH)
    }

    private static func clampUpperOpen(_ value: Double) -> Double {
        if value <= 0.0 { return 0.0 }
        if value >= 1.0 { return 1.0 - Double.ulpOfOne }
        return value
    }
}
