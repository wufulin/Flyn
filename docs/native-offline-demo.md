# Flyn 原生 macOS 离线双窗口三路演示说明

本文档记录 Flyn 首轮原生客户端（`App/Flyn` + `Packages/FlynKit`）的离线构建基线、零副作用隔离边界、架构与交互契约（含 FLYN-007 第一次返工修复），以及供独立验收复核的无头回归入口与未测边界声明。

## 1. 交付边界与离线隔离

首轮原生客户端默认以 **`.offlineDemo` 离线演示模式**启动：

- **双窗口三路画面**：主窗口承载两路可控回放设备（演示 A、演示 B，各具独立水印 `WM-A`/`WM-B`、动态标靶轨道与独立计数），副窗口承载一路常驻仅投屏只读设备（演示 C，水印 `WM-C`，常驻锁图标与「仅投屏」标识，无任何可控入口）。
- **单实例窗口与弹层隔离**：主窗与副窗均使用 SwiftUI 单实例 `Window` 场景，重复触发开窗或快捷键仅复用唯一实例；冷启动打开副窗不弹出「副窗口已重开」横幅且保持主窗焦点与空全局输入目标。每个弹层/Sheet 明确绑定归属窗口，打开时同步撤权并在指针与快捷键双层阻断输入。
- **零副作用硬隔离**：通过 `RealDeviceSideEffectGateway` / `OfflineZeroSideEffectGateway` 依赖注入隔离真机入口。离线演示路径不触发真机枚举（`devicectl`/`adb`）、不启动外部驱动（`scrcpy`/`uvx`/`pymobiledevice3`）、不下发真实设备输入，也不执行 `ProcessSupervisor.recoverOrphans()` 或读写用户真实会话账本（`~/Library/Application Support/Flyn/process-ledger.json`）。

## 2. 架构与并发契约修复（FLYN-005 / FLYN-007 / ADR 0006）

1. **生产与无头测试共用事件协调器（`OfflineWorkspaceEventCoordinator`）**：
   - `App/Flyn`（`WorkspaceViewModel` + `DeviceMetalSurfaceView` + `FlynApp`）与无头回归测试直接驱动同一生产协调器，不再由测试替身绕开 App 事件调度路径。
   - 指针按下/拖动/抬起、快捷键、窗口激活与呈现回执按 FIFO 严格串行消费，消除异步按下与同步抬起乱序导致的漏击与 `activePress` 悬挂。
   - 应用失焦、切副窗、打开弹层、缩放变更与画布重绑在同步入口立即推进 `interactionEpoch` 并撤权；挂起中的异步按下恢复后若检测到代次变化则立即中止并同步撤权，严禁复活过期授权；按住期间缩放/视口变化立即取消旧手势且 0 发送。
2. **画布初始化与重绑原子失效（`DeviceMetalSurfaceView` + `DeviceSession`）**：
   - 无论首次初始化还是 `rebindIfNeeded`，`InteractiveMetalHostView` 均先保持 `MTKView.isPaused = true`，经 `OfflineWorkspaceEventCoordinator.bindSurfaceSynchronously` 先在 `permitBox` 临界区锁内同步失效旧授权与旧呈现凭据并写入新 `SurfaceBindingKey`，之后再调用 `MetalVideoRenderer.rebind(...)` 并启用渲染。
3. **三时间戳分离、唯一帧去重与掉线恢复冻结（`LatestFrameSlot` + `MetalVideoRenderer` + `DeviceSession`）**：
   - `LocalReplayProducer` 每次生产帧均同步更新 `DeviceSession` 帧元数据，消除运行时帧号脱节。
   - 严格区分三时间戳：
     - `producedAtNanoseconds`：后台生产/解码完成时间（统一 Mach 单调时钟）；
     - `submittedAtNanoseconds`：`commandBuffer.present(drawable)` 提交前时间（提交前为 `nil`）；
     - `presentedAtNanoseconds`：严格源自 `MTLDrawable.presentedTime`（与 `CACurrentMediaTime()` / `DispatchTime.now().uptimeNanoseconds` 同源换算）；当 `presentedTime <= 0` 或不可用时严格保持 `nil`，**绝不用回调到达时间冒充上屏时间**（回调到达时间仅记录于独立诊断字段 `callbackObservedAtNanoseconds`）。
   - `DeviceSession.recordPresentation(_:)` 与 `LatestFrameSlot.recordPresented(_:)` 对 `presentedAtNanoseconds == nil` 严格拒绝（递增 `missingDisplayTimestampReceiptCount`，绝不在无真实显示时间时解锁输入）。
   - 按 `(session.generation, binding, frameID)` 唯一帧去重，`MTKView` 30fps 重绘同一 15fps 帧不会重复上报回执或虚增 `presentedFrameCount`。
   - 模拟掉线冻结期间停止产帧并标记 `frameSlot.isFrozenForDisconnect = true`，拒绝计数零虚增；B 模拟恢复后保持 `.recoveringAwaitingPresentation(targetGeneration:)` 冻结态，仅当匹配新代次与当前绑定的新帧真实呈现后才解除冻结（且仍不自动选中）。
4. **最终校验、回放收包与撤权严格串行**：
   - `DeviceInputExecutor` 与 `AtomicInputPermitBox` 共用同一临界区锁，`grantInputAuthorization` 与 `revokeAuthorizationSynchronously` 同在该临界区锁内原子执行，保证单调 `authorizationSequence` 绝不复用或复活。
   - 预检（Phase 1）与测试屏障钩子位于锁外，避免持锁等撤权导致死锁；双向各 10 轮并发屏障测试以真实回放收包端与逐笔 `sequence`/时间线序号作为唯一断言依据。

## 3. 与原型及 ADR 0009 的交互差异（FLYN-004 / Muse）

| 行为项 | 离线原型 (`docs/prototype/Source/events.js`) | 原生首轮离线演示 (`OfflineWorkspaceController` + `WorkspaceView`) |
| --- | --- | --- |
| 初始输入目标 | 默认已选中首台设备 | 启动时全局输入目标为空（`nil`），主窗浏览 A/B、副窗浏览 C |
| 首击连击与已选连击 | 单击等待约 315 ms 以区分双击放大 | 未选设备真实连击（`down/up(1) + down/up(2)...` 与拖动抬起）整段只选不发；下一独立手势（`clickCount == 1`）才 +1；已选中设备上的正常快速连击全部下发，无 315 ms 等待或吞击 |
| 单机切目标与放大还原 | 画面双击放大、Esc 还原 | 不以画面双击放大作为承诺；`Space` / 显式按钮放大、`Esc` 还原（总览进单机按 `Esc` 还原回总览）；单机模式下经方向键/列表切另一台或右键放大另一台均先撤权、同步单机画面与目标、清空目标旧呈现凭据并等新单机绑定真实呈现后再允许选中 |
| 总览与黑边 | 演示布局导航 | 总览全程只导航（进入即撤权，点击拖动 0 发送）；黑边留白不选不发 |
| 焦点与窗口生命周期 | 单页面模拟 | 切副窗、点击 C、进总览、打开弹层、应用失焦同步撤权，回主窗或关弹层不自动恢复；关副窗后 C 保持只读归主窗末尾（主窗切换为 3 列 `[A,B,C]`），重开副窗显式移回同一 C 并清除主窗不可见浏览目标，A/B 会话代次与计数不重置 |
| 快捷键、焦点优先与可访问性 | 全局监听 | 快捷键限活动窗口，副窗 `C` 键不得改变主窗控制台；焦点按钮、文本输入框、菜单与弹层优先于单键快捷键（注：AppKit/SwiftUI `firstResponder` 在未开启系统全键盘访问时的按钮焦点表现需在实窗验收核实）；卡片与图标按钮提供无障碍名称/值/标识；尊重 Reduce Motion |
| Option 就地坐标与布局模型 | 展示放大镜与模拟坐标 | `Option` / `M` 在当前活动窗口就地显示设备名、水印、仅投屏状态与视频像素坐标（控制台收起与副窗 C 悬停均可用），不声称光学放大镜或实机标定；`WorkspaceLayoutMetrics` 直接接入 `WorkspaceView` 生产布局 |

## 4. 验证范围严格区分

| 类别 | 当前状态 | 覆盖范围与说明 |
| --- | --- | --- |
| **纯逻辑 / 无头回归已验证** | 已通过（同 SHA 自动执行） | `OfflineWorkspaceController`、`OfflineWorkspaceEventCoordinator`、`DeviceSession`、`DeviceInputExecutor`、`CoordinateMapper`、`LatestFrameSlot`、`MetalVideoRenderer`（三时间戳换算/去重/冻结抑制/重绑）、`WorkspaceLayoutMetrics`（无头布局模型契约）、离线零副作用边界、无签名 `xcodebuild` 与离线原型一致性检查 |
| **真实桌面实窗待验收** | **未测（禁止本阶段启动桌面窗）** | 真实 macOS 桌面双窗口目视/尺寸验收（主窗 `960×620`/`1280×800`/`1440×900`、副窗 `720×540` 与 C 归位 3 列实窗排版）、30 分钟实窗流畅度与真实显示器 `MTLDrawable.presentedTime` 上屏延迟 P95、真实 `AppKit`/`SwiftUI` `firstResponder` 键盘导航与右键菜单实窗行为、VoiceOver 朗读实测 |
| **真机与分发阶段未授权** | **未授权（硬隔离 0 调用）** | 真实 Android/iPhone 连接、ADB/CoreDevice/scrcpy/AirPlay 实机联调、真机多机并发与 30 分钟长稳、代码签名、公证、App Sandbox / entitlements 与对外分发 |

## 5. 构建与无头回归入口（供 Trace 复核）

以下全部命令均在仓库根目录（或隔离工作树根）执行，严格离线、不连接真机、不唤起桌面窗口、不写入用户真实会话账本：

```sh
# 1. 运行 FlynKit 全部 Swift 6 离线单元测试（显式禁用 env 门控真机烟雾入口）
env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
  FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
  swift test --package-path Packages/FlynKit

# 2. 单独运行 FLYN-007 返工反例回归集（Muse + Trace 合并 11 项反例，含共享协调器屏障、双向并发屏障、三时间戳与无头布局契约）
env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
  FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
  swift test --package-path Packages/FlynKit --filter FLYN007ReworkCounterexampleTests

# 3. 单独运行 FLYN-003 / FLYN-004 / FLYN-005 / FLYN-007 离线双窗口三路完整回归套件
env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
  FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
  swift test --package-path Packages/FlynKit --filter OfflineDualWindowRegressionTests

# 4. 单独运行 Media 三时间戳、presentedAt==nil 拒绝、唯一帧去重与渲染器重绑测试
env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
  FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
  swift test --package-path Packages/FlynKit --filter MediaPipelineTests

# 5. 无签名构建 macOS 原生 App（跳过签名证书与 Team ID）
xcodebuild -project Flyn.xcodeproj -scheme Flyn -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build

# 6. 验证离线原型单文件一致性与文档链接完整性
node scripts/check-prototype.cjs
```

修改 `project.yml` 后如需重建 `Flyn.xcodeproj`（需已安装 `xcodegen`）：

```sh
xcodegen generate --spec project.yml
```
