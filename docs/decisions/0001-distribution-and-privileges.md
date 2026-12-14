# 0001 分发形态与权限边界

- **状态**　提议
- **决定时间**　W1 作为工作假设写入，W2 路线评审确认
- **决策人**　待定
- **关联**　[0003](0003-iphone-bridge-delivery.md)、[0005](0005-process-supervision.md)、[开发方案 · 构建、隐私与回退](../macos-development-plan.md#构建隐私与回退)

## 工作假设

优先验证分发方案 A，使用 Developer ID 签名，启用 Hardened Runtime，不启用 App Sandbox。

**Flyn 和每台 iPhone 的桥接进程都以登录用户身份运行。** 桥接进程显式使用 `NativeRemotedTunnel`（`--native`），向 macOS 请求并持有目标设备的隧道。系统服务管理 `utun` 接口。Flyn 不为建立隧道请求管理员授权，不安装自己的 root 守护进程，也不在失败后自动提权。

开发者模式、有效配对、开发者磁盘映像（DDI）和 HID 服务仍需逐项检查。[拔线后的无线复测](../validation/2026-12-14-iphone-wifi.md)确认，已配对 iPhone 15 可由登录用户通过原生隧道连接视频与 HID 服务。[首次无线配对](../macos-development-plan.md#首次配对与日常连接)和无 Xcode 环境仍需单独验证。任一控制前提失效时，停止该设备的输入，保留可用的 AirPlay 画面。仅用 AirPlay 投屏时不建立开发者隧道。

## 单机验证记录

2026-12-14，仓库基线 `3bb4e5b`。在 Apple Silicon 开发机（macOS 26.7.3、Xcode 27.2）上，用 Python 3.12 和 pymobiledevice3 11.69.0 通过 USB 独立探测一台 iPhone 15（iOS 27.2.1），设备已配对并开启开发者模式。登录账户属于管理员组，探测进程的有效 UID 为 501，全程未使用 `sudo`。仓库尚无 Flyn 原生客户端。

| 路径 | 证据与限制 |
| --- | --- |
| [系统原生隧道](https://github.com/doronz88/pymobiledevice3/blob/v11.69.0/pymobiledevice3/remote/native_tunnel.py) | 从隧道断开状态连续两次建立连接并完成远程服务发现（RSD），耗时 496 ms、371 ms。两次均核对了设备身份，观察到新增的 `utun` 接口在会话关闭后消失。 |
| [进程内用户态隧道](https://github.com/doronz88/pymobiledevice3/blob/v11.69.0/pymobiledevice3/remote/userspace_tunnel.py)（`--userspace`） | 本机 `usbmuxd` 返回空设备列表，收到 `DeviceNotFoundError`。尚未进入建隧道阶段，无法据此判断权限。保留为独立验证项。 |
| [自行创建系统隧道](https://github.com/doronz88/pymobiledevice3/blob/v11.69.0/pymobiledevice3/cli/lockdown.py#L341-L355)（`lockdown start-tunnel`） | 此命令有 `sudo_required` 检查。本机同样先在设备发现阶段失败，未实测到权限拒绝，也未以 root 运行。 |

`devicectl` 在禁用自动挂载的查询中报告 DDI 可用且兼容。原生隧道发现 85 项服务。另一次约 32 秒的会话中，每隔约 5 秒读取一次设备信息并连接 Indigo HID 服务，7 次均成功。这次权限探测未发送输入。后续[独立 P0 实验](../validation/2026-12-14-iphone-p0.md)已在同一开发机上验证免提权触控。AirPlay 共存和多机并发仍待验证。

复查服务列表时，先从已授权的 USB 设备中选定唯一目标，将其 UDID 放入本地变量 `udid`。下列命令仅输出服务是否列出，不验证连接或触控效果。

```sh
uvx --python 3.12 pymobiledevice3==11.69.0 remote rsd-info --native --udid "${udid:?}" |
  jq -e '.Services | has("com.apple.coredevice.hid.indigo")'
```

## 分发方案

隧道免提权只解决了一项权限问题。Android 需要运行 adb 和访问 USB，AirPlay 依赖 Bonjour 和本地网络，iPhone 桥接还涉及 Python 运行时与原生扩展。沙盒、签名和公证需按实际交付组合验证。

| 方案 | 优点 | 代价与风险 |
| --- | --- | --- |
| A：Developer ID 签名，启用 Hardened Runtime，不启用 App Sandbox | 可尽早验证子进程、设备访问与公证流程 | 需核对每个组件的签名、权限和分发许可 |
| B：启用 App Sandbox，评估 Mac App Store 分发 | 通过商店安装和更新 | 子进程、USB、系统隧道和本地网络能否在沙盒中协同工作仍待验证 |
| C：内部 Beta 仅提供源码构建 | 可在获准环境中先做验证 | 安装门槛高，无法覆盖最终安装与授权体验 |

## 验证与重新评审条件

- **W1**　在干净的测试 Mac 上复测免提权建连，记录系统与工具版本。分别记录设备发现、隧道、DDI、服务连接和 P0 实际动作。排查 `usbmuxd` 枚举问题后单独复测 `--userspace`。
- **W2**　[上游实现](https://github.com/doronz88/pymobiledevice3/blob/v11.69.0/pymobiledevice3/remote/native_tunnel.py)提示原生连接可能与 `remoted` 争用 RSD。按 P1 验证 30 分钟共存、断线重连和双机隔离。使用已开启 Hardened Runtime 的签名样例验证 adb、接收端和桥接进程，按实测确定本地网络权限说明（`NSLocalNetworkUsageDescription`）、Bonjour 服务类型和所需 entitlement。
- **W11**　在未安装 Xcode 的干净 Mac 上用非管理员账户复测候选构建，覆盖首次配对、DDI 准备、建连、退出清理、签名与公证。开发机结果不能代替分发验收。

若两条免提权路径均无法满足目标环境，先保留仅投屏。只有确认阻断原因是必须由应用执行的特权操作时，才另行评审通过 `SMAppService` 注册的最小权限辅助程序，限定到指定设备的隧道创建与关闭，并审查调用方签名、安装、升级、卸载和权限回收。若 Apple 提供公开接口或 Beta 移除 iPhone 控制，重新评审分发方案。
