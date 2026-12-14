# 0001 分发形态与权限边界

- **状态**　提议
- **决定时间**　W1 作为工作假设写入，W2 路线评审确认
- **决策人**　待定
- **关联**　[0003](0003-iphone-bridge-delivery.md)、[0005](0005-process-supervision.md)、[开发方案 · 构建、隐私与回退](../macos-development-plan.md#构建隐私与回退)

## 背景

开发方案把 App Sandbox、本地网络权限、辅助进程签名和公证放到 W2 验证、W11 复核，但下面几项能力在设计阶段就会影响工程骨架：

- Android 需要启动 adb 子进程，并通过 USB 和本机回环与手机通信。
- AirPlay 接收端要在局域网广播 Bonjour 服务并监听端口。
- iOS 17 以后的开发者隧道通常要创建 utun 接口。按上游文档，这一步一般需要 root 权限；是否存在可用的用户态方案还需确认。
- iPhone 桥接在开发期依赖 Python 运行时和带原生扩展的包。

这些能力和 App Sandbox 基本无法兼容，Mac App Store 上架也就不现实。如果到 W11 才确认，工程结构、权限配置和安装流程都可能要返工。

## 可选方案

| 方案 | 优点 | 代价与风险 |
| --- | --- | --- |
| A：Developer ID 签名、不使用 App Sandbox、启用 Hardened Runtime，按需引入特权辅助程序 | 可以使用全部所需能力；公证路线清晰 | 需要设计特权辅助程序的安装、升级和卸载；安全审查范围更大 |
| B：启用 App Sandbox，争取上架 Mac App Store | 用户更容易信任，分发也方便 | 子进程、USB、root 隧道大多不可用，iPhone 控制和 Android 主线很可能都无法实现 |
| C：内部 Beta 只提供源码构建，不做签名分发 | 前期不用处理签名和公证 | 安装门槛高，无法验证真实的安装和权限体验，问题会推迟到公开发行前 |

## 建议

把方案 A 作为**工作假设**写入架构说明：使用 Developer ID 分发，不启用 App Sandbox，启用 Hardened Runtime。是否需要特权辅助程序，取决于 W1 对 iPhone 工具链的验证结果：

- 如果需要 root 隧道，用 SMAppService 注册的 launchd 守护进程实现，只开放「创建/关闭指定设备隧道」这类最小接口，并校验调用方的签名。
- 如果有可靠的用户态隧道，就不引入特权辅助程序。

本地网络权限说明（`NSLocalNetworkUsageDescription`）和 Bonjour 服务类型在 W2 确认实际需要哪些后再写入，不预先申请。

## 后果

- 原生工程从首日起启用 Hardened Runtime，不添加 sandbox entitlement。
- 如果引入特权辅助程序，在[进程监管](0005-process-supervision.md)中把它当作一类独立的受监管进程，并在 README 中写明安装、卸载和权限回收步骤。
- 开发方案的 W11「签名与公证」任务改为验证既定路线，不再负责选路。
- 不承诺 Mac App Store 版本，对外文案保持一致。

## 验证与重新评审条件

- W1：在干净的测试 Mac 上验证 iPhone 开发者隧道是否需要 root，并记录系统版本和工具版本。
- W2：用 Hardened Runtime 构建的样例运行 adb、接收端和桥接进程，确认不需要额外的 entitlement；不行的话记录缺少哪一项。
- 如果 Apple 提供了公开的设备投屏或控制 API，或者 iPhone 控制被移出 Beta，重新评审。
