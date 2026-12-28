# Flyn 原生 macOS 离线独立多窗口三路演示说明

本文档记录 Flyn 首轮原生客户端（`App/Flyn` + `Packages/FlynKit`）的最新原生窗口模型（**1 个独立浅色半透明控制台浮窗 + 每屏 1 个独立顶层无边框原生 `NSWindow`**）、原图几何校准结果、零副作用离线隔离边界、架构与并发契约，以及供独立验收复核的无头回归入口与未测边界声明。

## 1. 交付形态、窗口模型与离线隔离

首轮原生客户端默认以 **`.offlineDemo` 离线演示模式**启动，采用原生多窗口架构（彻底取消深蓝大容器与共享画布窗口）：

- **1 个独立浅色半透明控制台浮窗（`FloatingConsoleWindow`）**：
  - 独立于所有设备屏幕，默认停靠于屏幕右侧垂直居中，宽 `clamp(screenW × 18.8%, 248, 306) pt`、圆角 `23 pt`、内边距 `12 pt`，高度随设备行数自适应；收起后切换为右上角紧凑浮条（`246 × 44 pt`），随时可恢复。
  - 强浅色高对比外观（Aqua 毛玻璃 + 高对比文字/浅蓝胶囊选中行 `#C9E2FE` 与清晰蓝字 `#0057C7`），顶部复用打包资源 `FlynMark.png` 叠翼品牌图标、标题、`本地回放` 标签及「恢复已关闭设备窗 / 离线隔离审计」入口；分段切换 `平铺 | 聚焦 | 总览`；展示真实就绪/掉线计数（`3 台就绪` / `2 就绪 · 1 掉线` / `2 就绪 · 1 恢复中`，避免「离线 + 在线」歧义，绝不伪造多余设备）与常驻右侧 `4 台 / 页` 排布容量菜单；瞬态反馈仅原位替换固定 `24 pt` 状态槽左侧状态文本（保留右侧 `3/4 台 / 页` 菜单入口与完整 `.help`/无障碍值，经 `ConsoleStatusBannerState` 单调序号防止恢复后残留旧关闭提示或被迟到回调/旧定时器误覆写与误清），布局公式核算三路紧凑控制台恒定 `296 pt`、`0 pt` 高度差与 `0 pt` 工具行位移；底部 6 个单色图标全部绑定真实可用功能（旋转 90°、模拟 B 掉线/恢复、Option/M 精准像素坐标、内存截图、显隐画外名签、收起控制台）。
- **每台显示设备 1 个独立顶层无边框原生窗口（`BorderlessDeviceWindow`）**：
  - 首轮默认运行真实三路离线回放：可控演示 A（`iPhone 15 Pro`，`590×1278`，水印 `WM-A`）、可控演示 B（`Pixel 9 Pro`，`640×1428`，水印 `WM-B`）、常驻仅投屏演示 C（`iPhone Air`，`630×1368`，对齐原型 `1260×2736` 半尺寸，同宽下与 A 高差 `≤ 2%`，水印 `WM-C`，常驻 `lock.fill` 与「仅投屏」标识且无可控入口）；排版引擎同时完整支持 1/2/3/4/N 台独立窗口排布。
  - 窗口之间露出真实 macOS 桌面，按设备分辨率比例呈现圆角与柔和阴影，视频四角严格 `0` 徽标与 `0` 调试浮字遮挡；重写 `canBecomeKey = true` / `canBecomeMain = true` 确保无边框窗口真实收发焦点与快捷键。
  - **画外底部完整 `30 pt` 拖窗与短签区**：视频正下方 `30 pt` 画外区域全部作为 `WindowDragHandleRepresentable` 拖窗触发区（`6 pt` 顶距 + `24 pt` 深底白字机型短签），画内 100% 保留给手机触控手势；当前输入目标在短签左侧显示经验证可用的 macOS 系统符号 `cursorarrow`，只读设备 C 常显 `lock.fill` + `仅投屏`，短签不堆砌 `#0` 冗余计数（累计计数统一保留在控制台行与无障碍值中）；单窗支持独立移动、等比缩放（`aspectLockedWindowSize`）、单独关闭与从控制台恢复，拖窗/缩放/导航严格 `0` 控制写入、绝不联动其他设备窗，关闭或重开任意设备窗绝不重置任何设备的会话代次与累计计数。
  - **窗口几何与内容缩放彻底分离、手动位置持久化、重按「平铺」立即规整与冷启防重入**：拖边等比缩放仅更新该设备窗自身几何尺寸与 `manualDeviceFrames` 覆盖，绝不改写内容 `zoomScale`（默认 `1.0` 始终精确铺满新视口，消除 80% 二次缩小与 105% 边缘裁切）；主动按键缩放（`=`/`-`/`0`）独立控制内容缩放且不改变外窗尺寸。手动拖动或缩放后的设备窗位置与尺寸在开关 Option、切换显名、切焦点或状态刷新期间严格保留；`OfflineWorkspaceController.explicitLayoutActionRevision` 纳入生产共享 `DesktopWindowLayoutSignature`，当用户已在「平铺」模式拖动设备窗后再次点击「平铺」或恢复全部窗口时立即翻转布局签名并规整回位。`DesktopWindowManager` 经 `DeviceCore.DesktopWindowLifecycleGate` 实施登记先行、`delegate` 后置、嵌套程序变更隔离与单通道防重入同步，消除冷启 `setContentViewController:` 同步回流 `windowDidResize:` 的递归风险。
  - **外部非激活 Option HUD（0 窗内透明占位 + 实窗坐标避让 + 无冲突集合行为）**：Option 关闭时设备窗内绝不保留额外 `44 pt` 透明占位区；`PrecisionHUDWindow` 仅保留 `[.transient, .ignoresCycle]`（移除 `.managed` 互斥冲突）并延迟至首次实际展示时按需创建，按各可见设备窗与控制台的**当前实时 `frame`**计算避让定位，显名显隐与 Option 开关对视频矩形的位移严格为 `0 pt`。
- **自然手机画面素材与精细矢量图标**：
  - 复用 `docs/prototype` 同源壁纸与示例图（作为独立副本打包至 `FlynKit_Media.bundle`，`docs/prototype/` 保持只读 0 改动），`SyntheticFrameGenerator` 按 390 pt 原型逻辑坐标系精细绘制每台手机图标与小组件（0 圆点/靶心退化）：A 具备天气/日历小组件、完整 4 行应用网格（视频/照片/相机/邮件、时钟/地图/天气/备忘录、文件/播客/计算器/健康、日历/设置）、搜索胶囊与 4 图标 Dock；B 具备动态花边时钟、4 色地图/邮件/相册/音乐及 Dock 与带右侧麦克风和镜头图标的搜索栏；C 具备托斯卡纳相册主图、7 帧缩略条与含清晰心形收藏图标的底部工具栏；同时保留真实点按波纹回显与断线冻结卡片（可选 `.diagnosticGrid` 用于离线调试）。
- **零副作用硬隔离**：
  - 通过 `RealDeviceSideEffectGateway` / `OfflineZeroSideEffectGateway` 依赖注入隔离真机入口。离线演示路径不触发真机枚举（`devicectl`/`adb`）、不启动外部驱动（`scrcpy`/`uvx`/`pymobiledevice3`）、不下发真实设备输入，也不执行 `ProcessSupervisor.recoverOrphans()` 或读写用户真实会话账本（`~/Library/Application Support/Flyn/process-ledger.json`）。

## 2. 生产布局几何校准实测（`DesktopWindowLayoutEngine`）

以下数值均由 `IndependentBorderlessWindowsTests` 在生产 `DesktopWindowLayoutEngine` 上直接计算并断言通过（全部场景满足 `0` 重叠、`0` 裁切、画外拖窗区严格 `30 pt`、窗内 Option 占位 `0 pt`、开关显名/Option 视频位移严格 `0 pt`）：

| 屏幕可用工作区（pt） | 设备路数 | 控制台尺寸 / 圆角 / 内边距（pt） | 单屏视频宽（pt） | 单屏视频高（pt） | 屏间距（pt） | 画外拖窗底槽 / Option 占位 |
| --- | --- | --- | --- | --- | --- | --- |
| `1881 × 826`（原图 2× 对照） | 4 台对照 | `306 × 335` / `r=23` / `pad=12` | `[336, 336, 336, 336]` | `[727, 749, 727, 727]` | `[29, 29, 29]` | `30 pt` / `0 pt` |
| `1512 × 894`（14" 实屏） | 3 台默认 | `284 × 296` / `r=23` / `pad=12` | `[356, 356, 356]` | `[771, 794, 773]`（C vs A 差 `0.26%`） | `[22, 22]` | `30 pt` / `0 pt` |
| `1512 × 893`（14" 实屏） | 4 台对照 | `284 × 335` / `r=23` / `pad=12` | `[262, 262, 262, 262]` | `[566, 583, 567, 566]` | `[22, 22, 22]` | `30 pt` / `0 pt` |
| `1920 × 1080`（1080p） | 3 台默认 | `306 × 296` / `r=23` / `pad=12` | `[464, 451, 463]` | `[1006, 1006, 1006]`（C vs A 差 `0.00%`） | `[29, 29]` | `30 pt` / `0 pt` |
| `1920 × 1080`（1080p） | 4 台对照 | `306 × 335` / `r=23` / `pad=12` | `[345, 345, 345, 345]` | `[747, 769, 747, 747]` | `[29, 29, 29]` | `30 pt` / `0 pt` |

## 3. 核心并发、隔离与安全契约（FLYN-005 / FLYN-007 / ADR 0006）

1. **生产与无头测试共用事件协调器（`OfflineWorkspaceEventCoordinator`）与三层作用域 Epoch**：
   - `App/Flyn`（`DesktopWindowManager` + `WorkspaceViewModel` + `DeviceMetalSurfaceView` + `FlynApp`）与无头回归测试直接驱动同一生产协调器。
   - 维护三层作用域 Epoch（`globalInteractionEpoch`、`windowInteractionEpochs[windowID]`、`deviceInteractionEpochs[deviceID]`），所有指针、快捷键、切窗、失焦、缩放、布局模式切换、弹层与单设备故障/旋转按 FIFO 串行消费并在入队瞬间同步撤权。
   - 控制台列表选择显式区分发起窗口（`.console`）与设备展示窗口（`.device(id)`）：点击仅投屏 C 立即同步撤权 A/B 并仅推进一次 `globalInteractionEpoch`（消费阶段不重复推进），绝不伪造设备窗激活或授予 C 输入权。
   - 快捷键严格由 `FlynAppDelegate.handleLocalKeyDown` 根据 `event.window` 在窗口注册表中解析真实来源窗；已注册的 `.floating` 控制台浮窗绝不被误判为系统模态阻断。
2. **画布初始化、同槽重绑与真实呈现门禁（`DeviceMetalSurfaceView` + `SurfaceRebindTracker` + `DeviceSession`）**：
   - 初始化与 `rebindIfNeeded` 均先保持 `MTKView.isPaused = true`，经 `bindSurfaceSynchronously` 在临界区锁内同步清空旧呈现凭据、撤销旧授权并注册新 `SurfaceBindingKey`，之后再绑定 `MetalVideoRenderer` 并开启绘制；拆卸时由 `viewDidMoveToWindow`/`dismantleNSView` 停绘。
   - 严格区分三时间戳：`producedAtNanoseconds`、`submittedAtNanoseconds` 与源自 `MTLDrawable.presentedTime` 的 `presentedAtNanoseconds`（不可用时保持 `nil` 并被门禁拒绝，绝不伪造上屏时间）；按 `(session.generation, binding, frameID)` 唯一帧去重。
   - 模拟 B 掉线时仅冻结 B 并保持 A/C 不受影响；恢复进入 `.recoveringAwaitingPresentation(targetGeneration:)`，仅当匹配新代次与当前绑定的新帧真实呈现后解除冻结，且不自动选中。
3. **最终校验、回放收包、撤权串行、按窗不可变截图回调与快照单调性**：
   - `DeviceInputExecutor` 与 `AtomicInputPermitBox` 同锁串行化最终校验、同步写入与撤权，消除 TOCTOU；`DeviceSession` 在 `snapshotLock` 内保证 `(session.generation, authorizationSequence)` 单调不倒退。
   - 内存截图预览由 `makeScreenshotSheetCallbacks(for:presentationID:)` 生成不可变关闭句柄（按窗口 + 唯一 `presentationID` + `windowSessionGeneration` 托管），普通窗口 Sheet 撤权严格限于本窗作用域，系统应用级模态（`NSApp.modalWindow`）独立触发同步全局撤权。

## 4. 验证范围严格区分

| 类别 | 当前状态 | 覆盖范围与说明 |
| --- | --- | --- |
| **静态与构建检查** | 已通过（同 SHA 自动执行） | Swift 6 严格并发编译、无签名 `xcodebuild`（含 `FlynKit_Media.bundle` 资源打包）、`node scripts/check-prototype.cjs`、`docs/prototype/` 与 `docs/validation/` 相对 `origin/main` 0 改动、PR #14 双 CI 检查 |
| **离屏无头回归已验证** | 已通过（同 SHA 自动执行） | `Packages/FlynKit` 全量 99 项单元测试（97 项离线通过 + 2 项真机烟雾显式跳过；新增 `FLYN006ConsoleBannerAndHeightTests` 验证恢复全部/单机重开即时清除旧关闭提示、单调序号拒绝迟到回调与过期定时器，以及纯逻辑布局公式核算下仅替换 24 pt 状态槽左侧文本并常驻右侧每页台数 Menu 时保持三路 `296 pt`、`0 pt` 高度差与 `0 pt` 工具行位移；注：真实 AppKit 窗口内 `NSHostingController` 实窗高度仍属实窗待验收项；保留全部 `FLYN006Round7PolishTests`、`SyntheticFramePolishTests`、`FLYN006Round6RegressionTests`、`IndependentBorderlessWindowsTests`、FLYN-007 并发与反例回归、`Media` 三时间戳/去重与零副作用边界） |
| **真实桌面实窗待验收** | **未测（本阶段禁止启动桌面窗）** | 真实 macOS 桌面独立无边框窗与浅色半透明控制台目视验收（含 [FLY-004 四项待执行桌面实窗观察用例](validation/2026-12-28-native-window-offline-regression.md#3-必须在桌面观察的实窗验收用例ac-06--全部待执行)：显示与缩放、设备切换、断线、关闭重开，以及 `1512×893` / `1920×1080`、窗间真实桌面透出、高对比可读性、外部 Option HUD 实窗表现、5 分钟连续运行稳定性基线、真实显示器 `MTLDrawable.presentedTime` 上屏延迟与 VoiceOver 朗读） |
| **真机与分发阶段未授权** | **未授权（硬隔离 0 调用）** | 真实 Android/iPhone 连接、ADB/CoreDevice/scrcpy/AirPlay 实机联调、真机多机并发与长稳、代码签名、公证、App Sandbox / entitlements 与对外分发 |

## 5. 构建与无头回归入口（供独立验收复核）

以下全部命令均在仓库根目录（或隔离工作树根）执行，严格离线、不连接真机、不唤起桌面窗口、不写入用户真实会话账本：

```sh
# 1. 运行 FlynKit 全部 Swift 6 离线单元测试（显式禁用 env 门控真机烟雾入口）
env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
  FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
  swift test --package-path Packages/FlynKit

# 2. 单独运行 FLYN-006 阶段 B 回归集（P0 冷启防重入 / ① 消除二次缩放 / ③ 手动位置保留与 HUD 实窗避让）
env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
  FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
  swift test --package-path Packages/FlynKit --filter FLYN006Round6RegressionTests

# 3. 单独运行独立无边框多窗口与原图几何校准回归集（含 1881x826 / 1512x893 / 1920x1080 实测）
env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
  FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
  swift test --package-path Packages/FlynKit --filter IndependentBorderlessWindowsTests

# 3. 单独运行 FLYN-006/007 核心并发、屏障、撤权与按窗弹层回归套件
env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
  FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
  swift test --package-path Packages/FlynKit --filter FLYN007

# 4. 单独运行 Media 自然手机帧、三时间戳、唯一帧去重与渲染器重绑测试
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
