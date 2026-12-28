# Android USB 投屏原生客户端离线接入与离屏渲染复验记录（离线 · 未连接真机）

> [!IMPORTANT]
> **离线验证边界声明（AC-06）**：本记录全部结果均为**未连接物理真机的纯离线验证**（采用脱敏 `adb host:track-devices-l` 协议样本注入、`scrcpy 5.0.1` H.264 视频流回放、模拟 USB 会话传输及无窗离屏 Metal GPU 像素读回）。全程未连接真实 Android 手机、未启动或重启共享 `adb server`、未打开任何原生桌面 `NSWindow`、未抢占焦点或注入系统键鼠。**本结果仅计为离线客户端集成回归通过，严禁计为真机通过，也不能证明真实 Android USB 硬件兼容性、性能或长稳表现。**

[技术验证进度](README.md) · [架构说明](../architecture.md) · [开发方案 · 验证进度](../macos-development-plan.md#验证进度) · [ADR 0004](../decisions/0004-adb-server-strategy.md) · [ADR 0005](../decisions/0005-process-supervision.md)

## 环境与基线

- **日期**：`2026-12-28`（CST）。
- **工单与分支**：`FLY-005`（分支 `codex/fly-005-android-usb`，起始基线 `origin/main` 提交 `6ced1534a36674b414250cfc50a34c708313c8ba`）。
- **执行主机与环境**：`macmini`（Apple Silicon `arm64`，macOS 15.0 部署基线，Swift 6.0 严格并发模式，无签名 Debug 构建，0 个新增第三方依赖或二进制）。
- **离线隔离门控**：执行测试时显式清空并置 `0` 全部真机与实窗门控环境变量（`FLYN_LIVE_ANDROID_SMOKE=0`、`FLYN_LIVE_IPHONE_SMOKE=0`、`FLYN_LIVE_DESKTOP_METAL_VALIDATION=0`、`FLYN_LIVE_ANDROID_FORMAL_ACCEPTANCE=0`），物理设备接入数为 `0`。

## 脱敏回放与模拟传输方法

沿用项目已批准的工具链协议（`adb host:track-devices-l` + `scrcpy 5.0.1`），在不启动外部子进程的前提下贯通原生客户端发现、会话、渲染与资源回收链路：

1. **USB 发现与授权状态分流**（[AndroidUsbCastingCoordinator.swift](../../Packages/FlynKit/Sources/AndroidBridge/AndroidUsbCastingCoordinator.swift) + [WorkspaceViewModel.swift](../../App/Flyn/WorkspaceViewModel.swift)）：
   - 通过 `AdbTrackDevicesDemuxer` 解析 4 字节十六进制长度前缀的脱敏 `track-devices -l` 字节流，过滤非 USB（无线）条目，按 `DeviceIdentityToken` 在 `DeviceRegistry` 中绑定稳定的内部 `deviceID` 与授权状态（`.authorized` / `.unauthorized` / `.unavailable`）。
   - 在创建视频会话或申请传输资源前强制检查该设备的 USB 授权状态，完整记录状态变迁轨迹（`stateTransitions`）与会话启动记录（`sessionLaunchRecords`），防止只看最终状态漏掉未授权设备的短暂启动。
2. **`scrcpy 5.0.1` 离线回放传输与离屏原生视图渲染**（[NativeVideoSurfaceView.swift](../../Packages/FlynKit/Sources/Media/NativeVideoSurfaceView.swift) + [MetalVideoRenderer.swift](../../Packages/FlynKit/Sources/Media/MetalVideoRenderer.swift)）：
   - `ReplayScrcpyUsbStreamTransport` 在单会话独立串行队列上驱动真实 `ScrcpyStreamDemuxer`（64B 设备名 + 4B `h264` + 12B 初始会话包 + 12B 配置/关键帧包 + 流中旋转 12B `sessionSizeChanged` 包）与 `VideoToolboxDecoder` 硬件解码（输出真实 NV12 `CVPixelBuffer`）。
   - 帧从接收端解码一路保留原始 `(deviceID, SessionKey)` 至 `@MainActor` 绑定的原生视图 `NativeVideoSurfaceView`（`MTKView` / `NSView` 子类），在最终提交前再次核对设备与代次绑定，更新 `videoContentRect` 有效内容区域，并通过 `MetalVideoRenderer.renderOffscreen` 执行同源 Metal 顶点/片元着色器离屏渲染与四象限方向色块/黑边像素读回（0 个桌面 `NSWindow`）。
3. **按会话代次资源归属账本**（[AndroidUsbResourceTracker.swift](../../Packages/FlynKit/Sources/AndroidBridge/AndroidUsbResourceTracker.swift)）：
   - 明确区分跨会话借用的共享资源（`shared.adb-server`、`shared.usb-device-tracker`、`shared.metal-device`）与绑定至具体 `SessionKey(deviceID, generation)` 的独占资源（按会话 `scid` 隔离的远端临时 jar、单会话 `adb reverse` 隧道、回环视频套接字、服务端进程句柄、VideoToolbox 解码会话）。
   - 退出投屏时先停止接收该代次回调并推进失效水位线，再按归属逐笔释放独占资源；使用有序数组 `releaseCallLog`（不以 `Set` 去重掩盖重复释放）记录全部释放调用，并对归属不明、共享资源或异代次/异机资源的释放请求立即拦截。

## 离线样本与验收核对结果（AC-01 至 AC-06）

对应测试套件：[AndroidUsbNativeIntegrationOfflineTests.swift](../../Packages/FlynKit/Tests/AndroidBridgeTests/AndroidUsbNativeIntegrationOfflineTests.swift)。

| 验收项 | 计划与实际离线样本 | 核验方法与关键断言 | 结果标注 |
| --- | --- | --- | --- |
| **AC-01** USB 发现与未授权阻断 | 计划混合样本、动态授权/撤权变迁、并发快照交错（暂停旧快照注册期间插入新撤权快照）与启动挂起期撤权反例；实际执行全部完成 | 准确识别 3 台 USB 设备及授权状态；并发快照经单一 FIFO 队列按接收顺序串行应用，旧快照不覆盖新撤权；启动等待期收到未授权快照立即作废启动（`0` 传输启动、`stateTransitions` 全轨迹 `0` 次进入 `.starting`/`.casting`），失步帧回调 fail-closed 硬性返回 `false` | **离线通过**（未连接真机） |
| **AC-02** 已授权首帧显示在对应原生视图 | 计划 2 台已授权 USB 设备四象限 H.264 首帧、跨设备错投反例、跨段非连续 `CMBlockBuffer` 提取与按需重绘（`needsDisplay`）核验；实际执行全部完成 | `viewA`、`viewB` 分别绑定对应设备，离屏 Metal 渲染四象限像素与样本一致；非连续双段 `CMBlockBuffer` 跨段 NAL 提取与连续样本一致；提交有效首帧主动置 `needsDisplay = true`，旧代次/异机拒绝帧不触发重绘 | **离线通过**（未连接真机） |
| **AC-03** 旋转后按宽高比显示视频 | 计划在 `480×480` 正方形原生视口连续回放竖屏 `360×640`（`9:16`）→ 横屏 `640×360`（`16:9`）→ 回竖屏 `360×640`，另加 `.landscape90` 方向元数据旋转与按需重绘检查；实际执行全部完成 | 竖屏 `videoContentRect` 为 `(105, 0, 270, 480)`（宽高比 `0.5625`），旋转横屏后立即更新为 `(0, 105, 480, 270)`（宽高比 `1.7778`）并置 `needsDisplay = true`，左右展开区填满横屏四象限色块且上下留白无旧竖屏像素残留；回竖屏及 `90°` 方向元数据旋转均精确匹配 | **离线通过**（未连接真机） |
| **AC-04** USB 断线重连与迟到旧帧丢弃 | 计划同一设备 `Gen 1` 首帧 → 空快照拔线 → 缺席期重启阻断核验 → 重插授权建 `Gen 2` → 新首帧前后各注入 `Gen 1` 迟到帧；实际执行全部完成 | 投屏中拔线同步更新为离线，设备缺席期间调用启动/重连均被阻断；重新上线授权后递增至 `generation = 2`，新首帧前与首帧后注入 `Gen 1` 迟到帧均被丢弃，重连后 `renderCommitRecords` 仅含 `Gen 2` 帧且新画面未被覆盖 | **离线通过**（未连接真机） |
| **AC-05** 退出释放本会话资源并保留共享及其他会话资源 | 计划双机并发投屏、同设备双请求并发启动合并（单次启动/单次停止）、退出目标会话、重复退出/越权释放/旧代次延迟清理反例；实际执行全部完成 | 同设备并发启动合并复用同一会话与传输（无覆盖泄漏）；退出目标会话后有序 `releaseCallLog`（`5` 笔）与其预设独占资源清单逐笔相等（`0` 重复释放）；越权释放均被阻断；3 项共享资源与留存会话 5 项独占资源保持 `releaseCount == 0` 且持续可用 | **离线通过**（未连接真机） |
| **AC-06** 未连接真机结果明确标为离线 | 检查本验证记录、[技术验证进度表](README.md)与[开发方案验证进度](../macos-development-plan.md#验证进度) | 明确注明脱敏回放/模拟传输方法、完整复验命令与**离线**结果，[技术验证进度表](README.md)真机通过计数未因本轮离线测试上调 | **离线通过**（文档已核对） |

## 离线复验命令

在仓库或隔离 worktree 根目录执行以下命令（全程离线，不连接真机、不唤起桌面窗口、不触碰真实进程账本或共享 `adb server`）：

```sh
# 1. 单独复验 FLY-005 Android USB 原生接入与离屏渲染离线验收套件（AC-01 至 AC-05）
make test-flynkit FILTER=AndroidUsbNativeIntegrationOfflineTests

# 2. 等价的显式环境变量门控 Swift Testing 命令
env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
  -u FLYN_LIVE_DESKTOP_METAL_VALIDATION -u FLYN_LIVE_ANDROID_FORMAL_ACCEPTANCE \
  -u FLYN_LIVE_ANDROID_CONTROL_AUTHORIZED -u FLYN_LIVE_ANDROID_TEST_PAGE_COLLECTOR -u FLYN_LIVE_ANDROID_TARGET_FINGERPRINT -u FLYN_LIVE_ANDROID_RUN_FULL_SUITE \
  FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
  FLYN_LIVE_DESKTOP_METAL_VALIDATION=0 FLYN_LIVE_ANDROID_FORMAL_ACCEPTANCE=0 \
  swift test --package-path Packages/FlynKit --filter AndroidUsbNativeIntegrationOfflineTests

# 3. 运行全仓库统一离线检查（离线原型校验 + Markdown 链接校验 + FlynKit 全量离线单测 + Flyn.app 无签名构建）
make check
```

## 限制与下一步

1. **真机边界**：本轮仅证明原生客户端在脱敏协议回放、模拟 USB 传输和无窗离屏 Metal 渲染条件下的发现授权门禁、视图绑定、旋转宽高比、代次隔离与资源归属释放逻辑；**不能证明**真实 Android 手机的 USB 线缆物理插拔兼容性、不同厂商 ROM 的 `USB 调试` 弹窗行为、真实桌面 `NSWindow` 上屏帧率/延迟或长时间运行稳定性。
2. **后续计划**：在单独获准的真机串行窗口内，连接已授权 Android 测试机对 `Flyn.app` 完整桌面多窗口 USB 投屏、物理拔插重连恢复与 30 分钟连续稳定性开展实机验收，届时再按实测样本更新真机能力评级。
