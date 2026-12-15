import Foundation

/// 生产级桌面多窗口生命周期防重入协调器（P0 冷启动递归崩溃根治）：
///
/// 由 `App/Flyn/DesktopWindowManager` 直接持有并调用，同时供无头回归测试验证：
/// 1. 登记先行：任何控制台或设备窗创建均先确立唯一归属身份（`registeredConsoleWindow` / `registeredDeviceWindowIDs`），
///    再执行可触发 AppKit 同步回调的 `setContentViewController:` 与挂接 `delegate`，杜绝同一设备被重复创建；
/// 2. 嵌套安全的程序变更隔离（`programmaticMutationDepth`）：冷启建窗、程序布局、控制台尺寸微调与关窗重开期间
///    自动屏蔽 AppKit 同步回流的伪 `windowDidResize` / `windowDidMove`，初始化完成后立即恢复接收真实用户拖动/缩放；
/// 3. 单通道防重入同步守卫（`isSyncingWindows` + `needsResyncAfterCurrentPass`）：同步期间若由首帧绑定或状态更新
///    重入触发 `syncWindowsAndLayout`，仅记录待收尾标记并立即返回（0 栈递归），待本批全部窗口就绪后合并收尾一次。
@MainActor
public final class DesktopWindowLifecycleGate {
    public private(set) var programmaticMutationDepth: Int = 0
    public private(set) var isSyncingWindows: Bool = false
    public private(set) var needsResyncAfterCurrentPass: Bool = false

    public private(set) var registeredConsoleWindow: Bool = false
    public private(set) var registeredDeviceWindowIDs: Set<UUID> = []

    public private(set) var consoleCreationCount: Int = 0
    public private(set) var deviceCreationCounts: [UUID: Int] = [:]
    public private(set) var suppressedProgrammaticEventCount: Int = 0
    public private(set) var coalescedReentrantSyncCount: Int = 0
    public private(set) var maxObservedSyncDepth: Int = 0

    private var currentSyncDepth: Int = 0

    public init() {}

    public var isInProgrammaticMutation: Bool {
        programmaticMutationDepth > 0
    }

    /// 嵌套安全的程序化窗口变更作用域。
    @discardableResult
    public func withProgrammaticMutation<T>(_ body: () -> T) -> T {
        programmaticMutationDepth += 1
        defer { programmaticMutationDepth -= 1 }
        return body()
    }

    /// AppKit `windowDidMove` / `windowDidResize` 入口守卫：
    /// 程序化建窗与布局期间返回 `false` 并计入屏蔽统计；就绪后真实用户操作返回 `true`。
    public func shouldForwardUserWindowGeometryEvent() -> Bool {
        if isInProgrammaticMutation {
            suppressedProgrammaticEventCount += 1
            return false
        }
        return true
    }

    /// 单通道防重入同步守卫：同步期间发生重入仅置脏标记立即返回，绝不栈递归；当前轮结束后合并补跑。
    public func runSerializedSyncPass(_ body: () -> Void) {
        if isSyncingWindows {
            needsResyncAfterCurrentPass = true
            coalescedReentrantSyncCount += 1
            return
        }
        isSyncingWindows = true
        currentSyncDepth += 1
        maxObservedSyncDepth = max(maxObservedSyncDepth, currentSyncDepth)
        defer {
            currentSyncDepth -= 1
            isSyncingWindows = false
        }
        var remainingPasses = 0
        repeat {
            needsResyncAfterCurrentPass = false
            body()
            remainingPasses += 1
        } while needsResyncAfterCurrentPass && remainingPasses < 4
    }

    /// 确保独立控制台窗仅创建一次：先登记、再在程序化隔离作用域内执行建窗与挂载内容视图。
    @discardableResult
    public func ensureConsoleWindowOnce(_ create: () -> Void) -> Bool {
        guard !registeredConsoleWindow else { return false }
        registeredConsoleWindow = true
        consoleCreationCount += 1
        withProgrammaticMutation(create)
        return true
    }

    /// 确保指定设备的独立无边框窗仅创建一次：先登记 `deviceID`、再在程序化隔离作用域内执行建窗。
    @discardableResult
    public func ensureDeviceWindowOnce(deviceID: UUID, _ create: () -> Void) -> Bool {
        guard !registeredDeviceWindowIDs.contains(deviceID) else { return false }
        registeredDeviceWindowIDs.insert(deviceID)
        deviceCreationCounts[deviceID, default: 0] += 1
        withProgrammaticMutation(create)
        return true
    }

    public func markDeviceWindowUnregistered(deviceID: UUID) {
        registeredDeviceWindowIDs.remove(deviceID)
    }

    public func resetAll() {
        registeredConsoleWindow = false
        registeredDeviceWindowIDs.removeAll()
        needsResyncAfterCurrentPass = false
    }
}
