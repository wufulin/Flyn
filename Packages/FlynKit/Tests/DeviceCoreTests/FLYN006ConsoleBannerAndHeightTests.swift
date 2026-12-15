import CoreGraphics
import DeviceCore
import Foundation
import Testing

@Suite("FLYN-006 精准修复回归集（恢复后清除旧关闭提示与单调防覆写 / 控制台 296 pt 零高度跳动与零工具行位移）")
@MainActor
struct FLYN006ConsoleBannerAndHeightTests {

    @Test("问题 1：关 C 后立即恢复全部与单机重开必须即时清/刷恢复提示，旧回调与旧定时器按单调序号严禁覆写或误清")
    func restoreAndReopenClearStaleCloseBannerAndRejectOutOfOrderWritesAndTimers() async {
        let clock = ManualClock(initialNanoseconds: 1_000_000_000)
        let controller = OfflineWorkspaceController(clock: clock)
        let coordinator = OfflineWorkspaceEventCoordinator(controller: controller)
        await controller.bootstrapSessions(produceInitialMetadata: true)

        let devB = controller.deviceB
        let devC = controller.deviceC

        // 1. 关 C 后立即可见关闭提示；立即点击「恢复全部」入队瞬间即清掉过时关闭文案，恢复完成后立即显示恢复提示
        let revBeforeClose = controller.consoleStatusBanner.revision
        coordinator.dispatchCloseDeviceWindow(devC.id)
        await coordinator.drainPendingEvents()
        #expect(!controller.isDeviceWindowOpen(devC.id))
        #expect(controller.consoleStatusBanner.message == "已关闭 iPhone Air 窗口，可在控制台随时恢复")
        let firstCloseRev = controller.consoleStatusBanner.revision
        #expect(firstCloseRev > revBeforeClose)

        coordinator.dispatchRestoreAllDeviceWindows()
        // 入队瞬间即同步清掉过时关闭提示，无闪烁残留帧
        #expect(controller.consoleStatusBanner.message?.contains("已关闭") != true)
        await coordinator.drainPendingEvents()
        #expect(controller.isDeviceWindowOpen(devC.id))
        #expect(controller.consoleStatusBanner.message == "已恢复 iPhone Air 独立窗口")
        #expect(controller.lastStatusMessage == "已恢复 iPhone Air 独立窗口")
        let restoreRev = controller.consoleStatusBanner.revision
        #expect(restoreRev > firstCloseRev)

        // 2. 迟到的旧关闭异步回调携带旧序号尝试覆写：严格拒绝，不得覆盖「已恢复 iPhone Air 独立窗口」
        let rejectedLateWrite = controller.publishConsoleStatusBanner(
            "已关闭 iPhone Air 窗口，可在控制台随时恢复",
            expectedRevision: revBeforeClose
        )
        #expect(rejectedLateWrite == nil)
        #expect(controller.consoleStatusBanner.message == "已恢复 iPhone Air 独立窗口")
        #expect(controller.consoleStatusBanner.revision == restoreRev)

        // 3. 旧 2.2s 自动消失定时器携带 firstCloseRev 到期：严格拒绝，不得误清当前恢复提示
        let rejectedOldTimer = controller.clearConsoleStatusBanner(ifMatchingRevision: firstCloseRev)
        #expect(!rejectedOldTimer)
        #expect(controller.consoleStatusBanner.message == "已恢复 iPhone Air 独立窗口")

        // 4. 连续快速关 C → 单机重开 C → 再次关 C（同文案）：旧关闭定时器（firstCloseRev）绝不得误清第二次关闭提示
        coordinator.dispatchCloseDeviceWindow(devC.id)
        await coordinator.drainPendingEvents()
        let closeAgainRev1 = controller.consoleStatusBanner.revision
        #expect(controller.consoleStatusBanner.message == "已关闭 iPhone Air 窗口，可在控制台随时恢复")

        coordinator.dispatchReopenDeviceWindow(devC.id, isColdStart: false)
        await coordinator.drainPendingEvents()
        #expect(controller.isDeviceWindowOpen(devC.id))
        #expect(controller.consoleStatusBanner.message == "已恢复 iPhone Air 独立窗口")

        coordinator.dispatchCloseDeviceWindow(devC.id)
        await coordinator.drainPendingEvents()
        let closeAgainRev2 = controller.consoleStatusBanner.revision
        #expect(closeAgainRev2 > closeAgainRev1)
        #expect(controller.consoleStatusBanner.message == "已关闭 iPhone Air 窗口，可在控制台随时恢复")

        // 即使文案完全相同，来自前一次关闭的旧定时器也必须因序号不匹配而被拒
        #expect(!controller.clearConsoleStatusBanner(ifMatchingRevision: closeAgainRev1))
        #expect(controller.consoleStatusBanner.message == "已关闭 iPhone Air 窗口，可在控制台随时恢复")
        // 仅当匹配当前序号时方可正常自动消失
        #expect(controller.clearConsoleStatusBanner(ifMatchingRevision: closeAgainRev2))
        #expect(controller.consoleStatusBanner.message == nil)

        // 5. 同时关闭 B 与 C 后点击「恢复全部」应准确汇总为「已恢复 2 个独立窗口」
        coordinator.dispatchCloseDeviceWindow(devB.id)
        await coordinator.drainPendingEvents()
        coordinator.dispatchRestoreAllDeviceWindows()
        await coordinator.drainPendingEvents()
        #expect(controller.isDeviceWindowOpen(devB.id))
        #expect(controller.isDeviceWindowOpen(devC.id))
        #expect(controller.consoleStatusBanner.message == "已恢复 2 个独立窗口")
        #expect(controller.lastStatusMessage == "已恢复 2 个独立窗口")

        // 6. 若窗口已全部打开但仍存在过时「已关闭」提示，调用 restoreAllDeviceWindows 必须清除该过时提示
        coordinator.dispatchCloseDeviceWindow(devC.id)
        await coordinator.drainPendingEvents()
        #expect(controller.consoleStatusBanner.message?.contains("已关闭") == true)
        await controller.reopenDeviceWindow(devC.id, isColdStart: true)
        coordinator.dispatchRestoreAllDeviceWindows()
        await coordinator.drainPendingEvents()
        #expect(controller.consoleStatusBanner.message?.contains("已关闭") != true)
        #expect(controller.lastStatusMessage?.contains("已关闭") != true)
    }

    @Test("问题 2：控制台竖向布局模型在有/无 statusBanner 时保持三路 296 pt、右侧每页台数 Menu 槽位常驻且 0 pt 高度/工具行位移（离线公式验证）")
    func consoleStatusBannerProducesZeroHeightJumpAndZeroToolbarShift() {
        #expect(ConsoleVerticalLayoutMetrics.production.bannerPlacement == .inlineInStatusRowLeftSlot)

        let withoutBanner = DesktopWindowLayoutEngine.consoleVerticalLayout(
            deviceCount: 3,
            showsCoordinateLine: false,
            hasStatusBanner: false,
            maxScreenHeight: 894
        )
        let withBanner = DesktopWindowLayoutEngine.consoleVerticalLayout(
            deviceCount: 3,
            showsCoordinateLine: false,
            hasStatusBanner: true,
            maxScreenHeight: 894
        )

        print("[CONSOLE-HEIGHT-FORMULA] withoutBanner: nominal=\(withoutBanner.nominalWindowHeight) required=\(withoutBanner.contentRequiredHeight) effective=\(withoutBanner.effectiveWindowHeight) toolbarY=\(withoutBanner.bottomToolbarMinY) menuPreserved=\(withoutBanner.preservesPageCapacityMenuSlot)")
        print("[CONSOLE-HEIGHT-FORMULA] withBanner:    nominal=\(withBanner.nominalWindowHeight) required=\(withBanner.contentRequiredHeight) effective=\(withBanner.effectiveWindowHeight) toolbarY=\(withBanner.bottomToolbarMinY) menuPreserved=\(withBanner.preservesPageCapacityMenuSlot)")

        // 三路紧凑控制台布局模型常态恒为 296 pt，提示显隐不得产生 +31 pt 增长，且右侧每页台数 Menu 槽位始终保留
        #expect(withoutBanner.effectiveWindowHeight == 296)
        #expect(withBanner.effectiveWindowHeight == 296)
        #expect(withBanner.contentRequiredHeight <= 296)
        #expect(withBanner.effectiveWindowHeight - withoutBanner.effectiveWindowHeight == 0)
        #expect(withoutBanner.preservesPageCapacityMenuSlot)
        #expect(withBanner.preservesPageCapacityMenuSlot)
        // 底部工具行 Y 位移严格为 0 pt，状态槽仅替换左侧且行高不变，设备行位置不变
        #expect(withBanner.bottomToolbarMinY == withoutBanner.bottomToolbarMinY)
        #expect(withBanner.statusRowMinY == withoutBanner.statusRowMinY)
        #expect(withBanner.statusRowHeight == withoutBanner.statusRowHeight)
        #expect(withBanner.deviceListMinY == withoutBanner.deviceListMinY)

        // 开启 Option 坐标行（consolePrecisionRow）时，同样满足提示显隐 0 高度差与 0 工具行位移，且不超出自适应窗高
        let coordWithoutBanner = DesktopWindowLayoutEngine.consoleVerticalLayout(
            deviceCount: 3,
            showsCoordinateLine: true,
            hasStatusBanner: false,
            maxScreenHeight: 894
        )
        let coordWithBanner = DesktopWindowLayoutEngine.consoleVerticalLayout(
            deviceCount: 3,
            showsCoordinateLine: true,
            hasStatusBanner: true,
            maxScreenHeight: 894
        )
        #expect(coordWithBanner.effectiveWindowHeight == coordWithoutBanner.effectiveWindowHeight)
        #expect(coordWithBanner.contentRequiredHeight <= coordWithoutBanner.nominalWindowHeight)
        #expect(coordWithBanner.bottomToolbarMinY == coordWithoutBanner.bottomToolbarMinY)
        #expect(coordWithBanner.preservesPageCapacityMenuSlot)

        // 4 台扩展与收起态保持正常紧凑尺寸，0 回归
        let fourWithout = DesktopWindowLayoutEngine.consoleVerticalLayout(
            deviceCount: 4,
            showsCoordinateLine: false,
            hasStatusBanner: false,
            maxScreenHeight: 894
        )
        let fourWith = DesktopWindowLayoutEngine.consoleVerticalLayout(
            deviceCount: 4,
            showsCoordinateLine: false,
            hasStatusBanner: true,
            maxScreenHeight: 894
        )
        #expect(fourWithout.effectiveWindowHeight == 335)
        #expect(fourWith.effectiveWindowHeight == 335)
        #expect(fourWith.bottomToolbarMinY == fourWithout.bottomToolbarMinY)
        #expect(fourWith.preservesPageCapacityMenuSlot)
        #expect(DesktopWindowLayoutEngine.consoleCollapsedSize == CGSize(width: 246, height: 44))
    }
}
