import DeviceCore
import SwiftUI

/// 离线演示边界说明弹窗：首轮演示严格隔离真机发现、外部驱动启动与真实账本访问。
struct AddDeviceSheet: View {
    @Bindable var viewModel: WorkspaceViewModel
    let windowID: WorkspaceWindowID
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let counters = viewModel.sideEffectCounters
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("离线演示边界与零副作用审计")
                        .font(.title3.weight(.semibold))
                    Text("当前运行模式：离线演示（已禁用真机枚举、外部驱动与真实账本回收）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭") {
                    viewModel.dismissOfflineBoundaryInfo(in: windowID)
                    dismiss()
                }
                    .keyboardShortcut(.cancelAction)
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                auditRow("真机发现 / 枚举调用次数", value: counters.executedRealDeviceDiscoveryCalls)
                auditRow("外部驱动（adb / scrcpy / devicectl / uvx）启动次数", value: counters.executedExternalDriverLaunchCalls)
                auditRow("真实设备输入下发次数", value: counters.executedRealDeviceInputCalls)
                auditRow("旧进程 / 真实资源回收调用次数", value: counters.executedRealOrphanRecoveryCalls)
                auditRow("真实会话账本读写次数", value: counters.executedRealLedgerTouchCalls)
            }
            .padding(14)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            Text("说明：首轮离线演示仅运行本地合成三路画面（1 个独立控制台浮窗 + 每屏独立无边框原生窗口，A/B 可控、C 常驻仅投屏），真机联调将在后续独立授权阶段开启。")
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer()
        }
        .padding(20)
        .frame(width: 480, height: 320)
    }

    private func auditRow(_ title: String, value: Int) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
            Spacer()
            Text("\(value)")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(value == 0 ? Color.green : Color.red)
        }
    }
}
