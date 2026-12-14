# Flyn 原生 macOS 离线双窗口三路演示说明

本文档记录 Flyn 首轮原生客户端（`App/Flyn` + `Packages/FlynKit`）的离线构建基线、零副作用隔离边界、架构与交互契约差异，以及供独立验收复核的离屏回归入口。

## 1. 交付边界与离线隔离

首轮原生客户端默认以 **`.offlineDemo` 离线演示模式**启动：

- **双窗口三路画面**：主窗口承载两路可控回放设备（演示 A、演示 B，各具独立水印 `WM-A`/`WM-B`、动态标靶轨道与独立计数），副窗口承载一路常驻仅投屏只读设备（演示 C，水印 `WM-C`，常驻锁图标与「仅投屏」标识，无任何可控入口）。
- **零副作用硬隔离**：通过 `RealDeviceSideEffectGateway` / `OfflineZeroSideEffectGateway` 依赖注入隔离真机入口。离线演示路径不触发真机枚举（`devicectl`/`adb`）、不启动外部驱动（`scrcpy`/`uvx`/`pymobiledevice3`）、不下发真实设备输入，也不执行 `ProcessSupervisor.recoverOrphans()` 或读写用户真实会话账本（`~/Library/Application Support/Flyn/process-ledger.json`）。
- **未纳入本轮范围**：桌面实窗目视/尺寸实测、本机 30 分钟实窗流畅度与真实上屏 P95、真机联调、签名、公证与对外分发均未在本轮离线验证中覆盖，须由独立验收或后续授权阶段单独核验。

## 2. 架构与并发契约修复（FLYN-005 / ADR 0006）

1. **画布帧槽重绑与真实呈现回执**：
   - `DeviceMetalSurfaceView.updateNSView` 在设备 ID、窗口 ID 或 `LatestFrameSlot` 变化时递增 `bindingGeneration`，先通知上层清空旧呈现凭据，再原子重绑 `MetalVideoRenderer`（`rebind(frameSlot:bindingKey:onPresented:)`）。
   - `LocalReplayProducer` 与 `VideoToolboxDecoder` 生产/解码帧时严格保持 `presentedAtNanoseconds = nil`，严禁伪造上屏时间；真实 `presentedAtNanoseconds` 仅在 `MTLDrawable.addPresentedHandler` 呈现回调中构造 `PresentationReceipt` 写入，`LatestFrameSlot` 与 `DeviceSession` 分开统计帧生成时间与真实上屏时间。
   - `DeviceSession.recordPresentation(_:)` 仅接受匹配本窗、本画布、本次绑定、当前会话代次与当前几何版本的回执，拒绝异窗、旧绑定、旧代次、倒退帧号与倒退时间回执。
2. **最终校验、回放收包与撤权严格串行**：
   - `DeviceInputExecutor` 与 `AtomicInputPermitBox` 共用同一临界区锁，将最终许可校验、手势状态校验、同步写入 `SynchronousInputTransport.send(_:)` 与撤权/清空队列（`revokePermitAndDrain`）严格串行化，消除“校验后、写出前撤权”的 TOCTOU 竞态。
   - 预检（Phase 1）与测试屏障钩子位于锁外，避免持锁等撤权导致死锁。
   - 切目标、切副窗、点击 C、进总览、应用失焦与设备掉线均立即撤销输入授权并递增单调 `authorizationSequence`，旧授权序号永不复用。
   - 按下指针时固定目标、绑定、代次、几何、操作者与授权序号；正常同几何进帧不取消进行中手势；旋转、重绑或映射变化立即清空呈现凭据并冻结输入。

## 3. 与原型及 ADR 0009 的交互差异（FLYN-004）

| 行为项 | 离线原型 (`docs/prototype/Source/events.js`) | 原生首轮离线演示 (`OfflineWorkspaceController`) |
| --- | --- | --- |
| 初始输入目标 | 默认已选中首台设备 | 启动时全局输入目标为空（`nil`），主窗浏览 A/B、副窗浏览 C |
| 首击与快速连击 | 单击等待约 315 ms 以区分双击放大 | 首击未选中就绪设备（含同一连击、拖动抬起）仅选中不发；已选中可控设备点按与快速连击立即下发，无 315 ms 等待或漏发 |
| 放大与还原 | 画面双击放大、Esc 还原 | 不以画面双击放大作为承诺；统一使用 `Space` 或显式放大按钮进入单机放大、`Esc` 还原，且仅作用于当前活动窗口 |
| 总览与黑边 | 演示布局导航 | 总览全程只导航（进入即撤权，点击拖动 0 发送）；黑边留白不选不发 |
| 焦点与窗口生命周期 | 单页面模拟 | 切副窗、点击 C、进总览、应用失焦立即撤权，回主窗不自动恢复；关副窗后 C 保持只读归主窗末尾，重开副窗显式移回同一 C，A/B 会话代次与计数不重置 |
| 快捷键与可访问性 | 全局监听 | 快捷键限活动窗口，焦点按钮、文本输入框与弹层/Sheet 优先；名称区固定高度确保显隐 0 pt 位移；尊重 Reduce Motion；收起控制台仍保留全局输入摘要与 C 常驻锁和「仅投屏」 |
| 精准模式坐标 | 展示放大镜与模拟坐标 | 保留 `Option` / `M` 视频像素坐标显示，不声称光学放大镜或实机标定 |

## 4. 构建与离屏回归入口（供 Trace 复核）

以下全部命令均在仓库根目录执行，严格离线、不连接真机、不唤起桌面窗口、不写入用户真实会话账本：

```sh
# 1. 运行 FlynKit 全部 Swift 6 离线单元测试（含 2 个默认跳过的 env 门控真机入口）
swift test --package-path Packages/FlynKit

# 2. 单独运行 FLYN-003 / FLYN-004 / FLYN-005 / FLYN-007 离线双窗口三路完整回归套件
swift test --package-path Packages/FlynKit --filter OfflineDualWindowRegressionTests

# 3. 单独运行 Media 帧生成/真实呈现分离与渲染器重绑测试
swift test --package-path Packages/FlynKit --filter MediaPipelineTests

# 4. 无签名构建 macOS 原生 App（跳过签名证书与 Team ID）
xcodebuild -project Flyn.xcodeproj -scheme Flyn -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build

# 5. 验证离线原型单文件一致性与文档链接完整性
node scripts/check-prototype.cjs
```

修改 `project.yml` 后如需重建 `Flyn.xcodeproj`（需已安装 `xcodegen`）：

```sh
xcodegen generate --spec project.yml
```
