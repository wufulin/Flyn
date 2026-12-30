import CoreGraphics
import DeviceCore
import Foundation

/// 单次受控手势（定时点按、长按、滑动）的执行结果摘要。
public struct AndroidGestureExecutionResult: Sendable, Equatable {
    public let gestureID: UUID?
    public let downResult: InputDispatchResult
    public let moveResults: [InputDispatchResult]
    public let upResult: InputDispatchResult?
    public let requestedDwellMilliseconds: Int

    public init(
        gestureID: UUID?,
        downResult: InputDispatchResult,
        moveResults: [InputDispatchResult] = [],
        upResult: InputDispatchResult?,
        requestedDwellMilliseconds: Int = 0
    ) {
        self.gestureID = gestureID
        self.downResult = downResult
        self.moveResults = moveResults
        self.upResult = upResult
        self.requestedDwellMilliseconds = requestedDwellMilliseconds
    }

    /// 按下、全部中间移动与抬起均通过临界区下发才判定为完整成功。
    public var wasFullyDispatched: Bool {
        guard downResult.wasDispatched, let upResult, upResult.wasDispatched else {
            return false
        }
        return moveResults.allSatisfy(\.wasDispatched)
    }

    public var firstRejection: InputRejectionReason? {
        if case .rejected(let reason) = downResult { return reason }
        for move in moveResults {
            if case .rejected(let reason) = move { return reason }
        }
        if case .rejected(let reason) = upResult { return reason }
        return nil
    }
}

/// 面向 Android `control=true` 的受控动作编排器。
///
/// 安全边界（ADR 0006）：
/// - 所有触控与按键动作严格经 `InputRouter` → `DeviceInputExecutor` → `DevicePermitStateMachine` 单一权威状态机一次性令牌核验后发送，绝不绕过只读阻断、锁屏阻断、会话代次或几何代次门禁；
/// - 点按接触时长、长按停留与滑动步进等待全部发生在锁外异步挂起点，临界区内零 `await` / 零睡眠；
/// - 若停留或滑动中途发生仅投屏切换、流中旋转或会话断连，立即中止后续步骤并返回明确拒绝原因。
public enum AndroidControlSequencer {
    public typealias AsyncSleeper = @Sendable (UInt64) async throws -> Void

    public static let defaultSleeper: AsyncSleeper = { nanoseconds in
        if nanoseconds > 0 {
            try await Task.sleep(nanoseconds: nanoseconds)
        }
    }

    /// 执行一次带真实接触时长的单指点按（`touchDown` → 锁外接触等待 → `touchUp`）。
    /// 当 `contactMilliseconds == 0` 时退化为单次 `InputRouter.sendTap`。
    public static func performTap(
        router: InputRouter,
        deviceID: UUID,
        viewPoint: CGPoint,
        viewport: SurfaceViewport,
        contactMilliseconds: Int = 50,
        owner: InputOwner = .localUser,
        sleeper: AsyncSleeper = defaultSleeper
    ) async throws -> AndroidGestureExecutionResult {
        if contactMilliseconds <= 0 {
            let res = router.sendTap(to: deviceID, viewPoint: viewPoint, viewport: viewport, owner: owner)
            return AndroidGestureExecutionResult(
                gestureID: nil,
                downResult: res,
                moveResults: [],
                upResult: res,
                requestedDwellMilliseconds: 0
            )
        }

        let (gestureID, downRes) = router.beginGesture(
            on: deviceID,
            viewPoint: viewPoint,
            viewport: viewport,
            owner: owner
        )
        guard downRes.wasDispatched, let gestureID else {
            return AndroidGestureExecutionResult(
                gestureID: gestureID,
                downResult: downRes,
                moveResults: [],
                upResult: nil,
                requestedDwellMilliseconds: contactMilliseconds
            )
        }

        do {
            try await sleeper(UInt64(contactMilliseconds) * 1_000_000)
        } catch {
            router.cancelActiveGesture(forDevice: deviceID, channelTrusted: true)
            throw error
        }

        let upRes = router.endGesture(gestureID: gestureID, viewPoint: viewPoint, viewport: viewport)
        return AndroidGestureExecutionResult(
            gestureID: gestureID,
            downResult: downRes,
            moveResults: [],
            upResult: upRes,
            requestedDwellMilliseconds: contactMilliseconds
        )
    }

    /// 执行一次 Android 长按（先独立校验 `hold` 能力与仅投屏状态，再走 `touchDown` → 锁外等待 → `touchUp`）。
    public static func performLongPress(
        router: InputRouter,
        session: DeviceSession,
        viewPoint: CGPoint,
        viewport: SurfaceViewport,
        durationMilliseconds: Int = 750,
        owner: InputOwner = .localUser,
        sleeper: AsyncSleeper = defaultSleeper
    ) async throws -> AndroidGestureExecutionResult {
        let clampedDuration = max(100, durationMilliseconds)
        let snapshot = session.currentSnapshot
        if snapshot.isViewOnly {
            let reason = snapshot.capabilities.hold.reason ?? "仅投屏模式已阻断输入"
            return AndroidGestureExecutionResult(
                gestureID: nil,
                downResult: .rejected(.viewOnlyBlocked(reason: reason)),
                moveResults: [],
                upResult: nil,
                requestedDwellMilliseconds: clampedDuration
            )
        }
        guard snapshot.capabilities.hold.isAvailable else {
            let reason = snapshot.capabilities.hold.reason ?? "长按能力不可用"
            return AndroidGestureExecutionResult(
                gestureID: nil,
                downResult: .rejected(.capabilityUnavailable(capability: .hold, reason: reason)),
                moveResults: [],
                upResult: nil,
                requestedDwellMilliseconds: clampedDuration
            )
        }

        let (gestureID, downRes) = router.beginGesture(
            on: session.deviceID,
            viewPoint: viewPoint,
            viewport: viewport,
            owner: owner
        )
        guard downRes.wasDispatched, let gestureID else {
            return AndroidGestureExecutionResult(
                gestureID: gestureID,
                downResult: downRes,
                moveResults: [],
                upResult: nil,
                requestedDwellMilliseconds: clampedDuration
            )
        }

        do {
            try await sleeper(UInt64(clampedDuration) * 1_000_000)
        } catch {
            router.cancelActiveGesture(forDevice: session.deviceID, channelTrusted: true)
            throw error
        }

        let upRes = router.endGesture(gestureID: gestureID, viewPoint: viewPoint, viewport: viewport)
        return AndroidGestureExecutionResult(
            gestureID: gestureID,
            downResult: downRes,
            moveResults: [],
            upResult: upRes,
            requestedDwellMilliseconds: clampedDuration
        )
    }

    /// 执行一次分段线性滑动（`touchDown` → N 步 `touchMove` → `touchUp`）。
    /// 任一步被拒绝（例如中途旋转、切换仅投屏或断线）立即停止，不再发送后续移动或抬起。
    public static func performSwipe(
        router: InputRouter,
        deviceID: UUID,
        from startPoint: CGPoint,
        to endPoint: CGPoint,
        viewport: SurfaceViewport,
        steps: Int = 12,
        durationMilliseconds: Int = 360,
        owner: InputOwner = .localUser,
        sleeper: AsyncSleeper = defaultSleeper
    ) async throws -> AndroidGestureExecutionResult {
        let clampedSteps = max(2, steps)
        let clampedDuration = max(20, durationMilliseconds)
        let stepNanos = (UInt64(clampedDuration) * 1_000_000) / UInt64(clampedSteps + 1)

        let (gestureID, downRes) = router.beginGesture(
            on: deviceID,
            viewPoint: startPoint,
            viewport: viewport,
            owner: owner
        )
        guard downRes.wasDispatched, let gestureID else {
            return AndroidGestureExecutionResult(
                gestureID: gestureID,
                downResult: downRes,
                moveResults: [],
                upResult: nil,
                requestedDwellMilliseconds: clampedDuration
            )
        }

        var moveResults: [InputDispatchResult] = []
        moveResults.reserveCapacity(clampedSteps)

        do {
            for step in 1...clampedSteps {
                try await sleeper(stepNanos)
                let progress = Double(step) / Double(clampedSteps + 1)
                let point = CGPoint(
                    x: startPoint.x + (endPoint.x - startPoint.x) * progress,
                    y: startPoint.y + (endPoint.y - startPoint.y) * progress
                )
                let moveRes = router.updateGesture(gestureID: gestureID, viewPoint: point, viewport: viewport)
                moveResults.append(moveRes)
                if !moveRes.wasDispatched {
                    // 越界或中途失效时主动回收可能仍残留的手势状态，避免真机停留在按下态。
                    router.cancelActiveGesture(forDevice: deviceID, channelTrusted: true)
                    return AndroidGestureExecutionResult(
                        gestureID: gestureID,
                        downResult: downRes,
                        moveResults: moveResults,
                        upResult: nil,
                        requestedDwellMilliseconds: clampedDuration
                    )
                }
            }

            try await sleeper(stepNanos)
        } catch {
            router.cancelActiveGesture(forDevice: deviceID, channelTrusted: true)
            throw error
        }
        let upRes = router.endGesture(gestureID: gestureID, viewPoint: endPoint, viewport: viewport)
        return AndroidGestureExecutionResult(
            gestureID: gestureID,
            downResult: downRes,
            moveResults: moveResults,
            upResult: upRes,
            requestedDwellMilliseconds: clampedDuration
        )
    }

    @discardableResult
    public static func performHome(
        router: InputRouter,
        deviceID: UUID,
        owner: InputOwner = .localUser
    ) -> InputDispatchResult {
        router.sendAction(.home, to: deviceID, owner: owner)
    }

    @discardableResult
    public static func performBack(
        router: InputRouter,
        deviceID: UUID,
        owner: InputOwner = .localUser
    ) -> InputDispatchResult {
        router.sendAction(.back, to: deviceID, owner: owner)
    }
}

/// 5 × 5 点击精度网格中的单个采样点定义。
public struct CoordinateAccuracyGridPoint: Sendable, Equatable, Hashable {
    public let row: Int
    public let column: Int
    public let normalized: NormalizedPoint
    /// 是否属于最外圈 16 个边缘点（按验收口径需单独分列统计）。
    public let isEdgePoint: Bool

    public init(row: Int, column: Int, normalized: NormalizedPoint, isEdgePoint: Bool) {
        self.row = row
        self.column = column
        self.normalized = normalized
        self.isEdgePoint = isEdgePoint
    }

    public var label: String {
        "R\(row + 1)C\(column + 1)"
    }
}

/// 规范化的 5 × 5 点击精度测试网格（默认内缩 10%，避开 Android 全面屏状态栏与侧边返回手势区）。
public struct CoordinateAccuracyGrid: Sendable, Equatable {
    public let rows: Int
    public let columns: Int
    public let margin: Double
    public let points: [CoordinateAccuracyGridPoint]

    public init(rows: Int = 5, columns: Int = 5, margin: Double = 0.10) {
        let rCount = max(2, rows)
        let cCount = max(2, columns)
        let clampedMargin = min(max(margin, 0.0), 0.45)
        self.rows = rCount
        self.columns = cCount
        self.margin = clampedMargin

        let span = 1.0 - 2.0 * clampedMargin
        var generated: [CoordinateAccuracyGridPoint] = []
        generated.reserveCapacity(rCount * cCount)
        for r in 0..<rCount {
            let v = clampedMargin + span * (Double(r) / Double(rCount - 1))
            for c in 0..<cCount {
                let u = clampedMargin + span * (Double(c) / Double(cCount - 1))
                let isEdge = (r == 0 || r == rCount - 1 || c == 0 || c == cCount - 1)
                generated.append(
                    CoordinateAccuracyGridPoint(
                        row: r,
                        column: c,
                        normalized: NormalizedPoint(u: u, v: v),
                        isEdgePoint: isEdge
                    )
                )
            }
        }
        self.points = generated
    }

    /// 默认 5 × 5 网格（0.10 / 0.30 / 0.50 / 0.70 / 0.90，共 25 点：9 个内部点 + 16 个边缘点）。
    public static let standard5x5 = CoordinateAccuracyGrid(rows: 5, columns: 5, margin: 0.10)

    /// 展开每个点重复 `repeatsPerPoint` 次的采样序列（默认每点 3 次，单方向 75 次）。
    public func expandedPlan(repeatsPerPoint: Int = 3) -> [(point: CoordinateAccuracyGridPoint, repeatIndex: Int)] {
        let count = max(1, repeatsPerPoint)
        var plan: [(CoordinateAccuracyGridPoint, Int)] = []
        plan.reserveCapacity(points.count * count)
        for point in points {
            for repeatIdx in 1...count {
                plan.append((point, repeatIdx))
            }
        }
        return plan
    }

    /// 将展示空间归一化坐标投影为视口逻辑点（自动适配留白/黑边、缩放平移及 AppKit 左下原点）。
    public static func viewPoint(
        for normalized: NormalizedPoint,
        viewport: SurfaceViewport,
        frame: FrameSnapshot
    ) -> CGPoint? {
        guard let contentRect = CoordinateMapper.transformedContentRect(in: viewport, frame: frame),
              contentRect.width > 0, contentRect.height > 0 else {
            return nil
        }
        let topLeftX = contentRect.minX + CGFloat(normalized.u) * contentRect.width
        let topLeftY = contentRect.minY + CGFloat(normalized.v) * contentRect.height
        let y = viewport.isTopLeftOrigin ? topLeftY : (viewport.boundsSize.height - topLeftY)
        return CGPoint(x: topLeftX, y: y)
    }
}

/// 单次坐标精度采样记录（统一换算到当前有效视频像素坐标系）。
public struct CoordinateAccuracySample: Sendable, Equatable {
    public let gridPoint: CoordinateAccuracyGridPoint
    public let repeatIndex: Int
    public let expectedX: Double
    public let expectedY: Double
    public let observedX: Double
    public let observedY: Double
    public let videoSize: PixelSize

    public init(
        gridPoint: CoordinateAccuracyGridPoint,
        repeatIndex: Int,
        expectedX: Double,
        expectedY: Double,
        observedX: Double,
        observedY: Double,
        videoSize: PixelSize
    ) {
        self.gridPoint = gridPoint
        self.repeatIndex = repeatIndex
        self.expectedX = expectedX
        self.expectedY = expectedY
        self.observedX = observedX
        self.observedY = observedY
        self.videoSize = videoSize
    }

    /// 欧氏像素误差（px）。
    public var pixelError: Double {
        let dx = observedX - expectedX
        let dy = observedY - expectedY
        return (dx * dx + dy * dy).squareRoot()
    }

    /// 占有效画面短边的百分比（%，例如 0.5 表示 0.5%）。
    public var shortSidePercentError: Double {
        let shortSide = Double(max(1, min(videoSize.width, videoSize.height)))
        return (pixelError / shortSide) * 100.0
    }
}

public struct CoordinateAccuracyStats: Sendable, Equatable {
    public let count: Int
    public let p50PixelError: Double
    public let p95PixelError: Double
    public let maxPixelError: Double
    public let p50ShortSidePercent: Double
    public let p95ShortSidePercent: Double
    public let maxShortSidePercent: Double

    public static let empty = CoordinateAccuracyStats(
        count: 0,
        p50PixelError: 0,
        p95PixelError: 0,
        maxPixelError: 0,
        p50ShortSidePercent: 0,
        p95ShortSidePercent: 0,
        maxShortSidePercent: 0
    )
}

/// 5 × 5 点击精度汇总报告（按验收口径分别报告总体、内部点与边缘点）。
public struct CoordinateAccuracyReport: Sendable, Equatable {
    public let orientationLabel: String
    public let videoSize: PixelSize
    public let plannedSamples: Int
    public let observedSamples: Int
    public let outOfBoundsDispatches: Int
    public let overall: CoordinateAccuracyStats
    public let interior: CoordinateAccuracyStats
    public let edge: CoordinateAccuracyStats

    /// 纯映射回归门禁：全部样本到达、纯映射误差 ≤ 1.0 视频像素、黑边误发 = 0。
    public var passesPureMappingGate: Bool {
        observedSamples == plannedSamples
            && plannedSamples > 0
            && outOfBoundsDispatches == 0
            && overall.maxPixelError <= 1.0
    }

    /// 真机精度验收门禁：全部样本有回读、总体 P95 ≤ 有效画面短边 1.0%、黑边误发 = 0。
    public var passesLiveAccuracyGate: Bool {
        observedSamples == plannedSamples
            && plannedSamples > 0
            && outOfBoundsDispatches == 0
            && overall.p95ShortSidePercent <= 1.0
    }
}

public enum CoordinateAccuracyEvaluator {
    public static func evaluate(
        orientationLabel: String,
        videoSize: PixelSize,
        plannedSamples: Int,
        samples: [CoordinateAccuracySample],
        outOfBoundsDispatches: Int
    ) -> CoordinateAccuracyReport {
        let interiorSamples = samples.filter { !$0.gridPoint.isEdgePoint }
        let edgeSamples = samples.filter { $0.gridPoint.isEdgePoint }

        return CoordinateAccuracyReport(
            orientationLabel: orientationLabel,
            videoSize: videoSize,
            plannedSamples: plannedSamples,
            observedSamples: samples.count,
            outOfBoundsDispatches: outOfBoundsDispatches,
            overall: summarize(samples),
            interior: summarize(interiorSamples),
            edge: summarize(edgeSamples)
        )
    }

    private static func summarize(_ samples: [CoordinateAccuracySample]) -> CoordinateAccuracyStats {
        guard !samples.isEmpty else { return .empty }
        let pxSorted = samples.map(\.pixelError).sorted()
        let pctSorted = samples.map(\.shortSidePercentError).sorted()
        return CoordinateAccuracyStats(
            count: samples.count,
            p50PixelError: percentile(pxSorted, p: 0.50),
            p95PixelError: percentile(pxSorted, p: 0.95),
            maxPixelError: pxSorted.last ?? 0,
            p50ShortSidePercent: percentile(pctSorted, p: 0.50),
            p95ShortSidePercent: percentile(pctSorted, p: 0.95),
            maxShortSidePercent: pctSorted.last ?? 0
        )
    }

    /// 最近秩（nearest-rank）分位数，与真机验收统计口径一致。
    private static func percentile(_ sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let clamped = min(max(p, 0.0), 1.0)
        let rank = Int(ceil(clamped * Double(sorted.count)))
        let index = min(max(rank - 1, 0), sorted.count - 1)
        return sorted[index]
    }
}

/// 真机有控输入双门控校验器。
///
/// 必须同时满足以下 3 项条件，才允许向授权 Android 真机下发任何触控或按键：
/// 1. 显式设置 `FLYN_LIVE_ANDROID_CONTROL_AUTHORIZED=1`（与只读烟雾开关 `FLYN_LIVE_ANDROID_SMOKE` 彻底隔离）；
/// 2. 显式提供指向本机回环（`127.0.0.1` / `localhost`）的无敏感测试页采集器地址 `FLYN_LIVE_ANDROID_TEST_PAGE_COLLECTOR`；
/// 3. 显式指定唯一授权设备的脱敏指纹 `FLYN_LIVE_ANDROID_TARGET_FINGERPRINT`（与运行时探测到的唯一设备一致）。
public struct AndroidLiveControlGate: Sendable, Equatable {
    public let collectorBaseURL: URL
    public let expectedDeviceFingerprint: String

    public enum GateRejection: Error, Sendable, Equatable {
        case authorizationEnvMissing
        case collectorURLMissingOrNotLoopback
        case targetFingerprintMissing
        case deviceFingerprintMismatch(expected: String, actual: String)
    }

    public static func evaluate(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Result<AndroidLiveControlGate, GateRejection> {
        guard environment["FLYN_LIVE_ANDROID_CONTROL_AUTHORIZED"] == "1" else {
            return .failure(.authorizationEnvMissing)
        }
        guard let rawURL = environment["FLYN_LIVE_ANDROID_TEST_PAGE_COLLECTOR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              let components = URLComponents(string: rawURL),
              components.scheme?.lowercased() == "http",
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              let host = components.host?.lowercased(),
              (host == "127.0.0.1" || host == "localhost"),
              let port = components.port,
              (1...65535).contains(port),
              let url = components.url else {
            return .failure(.collectorURLMissingOrNotLoopback)
        }
        guard let fingerprint = environment["FLYN_LIVE_ANDROID_TARGET_FINGERPRINT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              fingerprint.range(of: "^dev-[0-9a-f]{8}$", options: .regularExpression) != nil else {
            return .failure(.targetFingerprintMissing)
        }
        return .success(AndroidLiveControlGate(collectorBaseURL: url, expectedDeviceFingerprint: fingerprint))
    }

    public func verifyTargetDevice(_ identity: DeviceIdentityToken) throws {
        let actual = identity.redactedFingerprint
        guard actual == expectedDeviceFingerprint else {
            throw GateRejection.deviceFingerprintMismatch(expected: expectedDeviceFingerprint, actual: actual)
        }
    }
}
