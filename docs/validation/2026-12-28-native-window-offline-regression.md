# macOS 原生窗口离线回归与待执行桌面实窗验收用例（FLY-004）

**2026-12-28，在隔离工作树 `codex/fly-004-macos`（基于 `6ced1534a36674b414250cfc50a34c708313c8ba`）上，沿原生离线演示梳理模拟帧到窗口呈现、设备切换、断线状态呈现和窗口关闭重开的完整生产路径，先以失败用例复现并最小修复 4 处窗口行为缺口，补齐覆盖显示与缩放（6 个观察点）、设备切换（含暂缓首帧与首帧前后晚到旧帧）、断线提示及关闭重开的离线确定性回归，并单列 4 项必须在真实 macOS 桌面观察的待执行实窗验收用例。**

- **验证范围严格区分**：
  - **已完成（离线回归 + 无签名构建）**：无签名编译 `Flyn.app`（Debug / `arm64`）与 `Packages/FlynKit` 全量 Swift 6 离线单测（含新增 `FLY004NativeWindowOfflineRegressionTests`），全程显式禁用真机与桌面实窗门控环境变量，不连接真机、不唤起任何原生 `NSWindow`、不抢占焦点、不注入系统键鼠。
  - **待执行（桌面实窗人工观察用例）**：离线测试与 GPU 离屏内存纹理渲染无法替代 WindowServer / CoreAnimation / `CAMetalLayer` 实窗合成时的瞬态闪帧、圆角阴影裁切与人工肉眼可读性核验；本文第 3 节所列 4 项桌面实窗用例**全部标为「待执行」**，本轮仅完成用例制定与审阅，未启动桌面窗口或桌面自动化。
  - **不在本轮范围**：真实手机连接、配对、真机投屏、多机长稳及投屏协议/输入安全边界改造。

[技术验证进度](README.md) · [原生离线演示说明](../native-offline-demo.md) · [架构说明](../architecture.md) · [开发方案 · 验收口径](../macos-development-plan.md#验收口径) · [术语表](../glossary.md)

## 1. 环境、基线与定位修复的窗口缺口

### 1.1 环境与起始基线

- **日期**：`2026-12-28`（CST）。
- **代码基线**：`origin/main` `6ced1534a36674b414250cfc50a34c708313c8ba`，任务分支 `codex/fly-004-macos`。
- **执行主机**：Mac mini（Apple Silicon `arm64`），Swift 6.0 严格并发模式，macOS 部署目标 `15.0`（开发暂定），无签名 Debug 构建（`CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO`）。
- **起始基线核对结果**（改动前）：
  - 执行 `make check` 退出码为 `0`：原型单文件校验通过，本地文档链接校验通过（31 个文件、347 条链接），`Packages/FlynKit` 原有 `142` 项测试（20 个 Suite）通过，`xcodebuild` 无签名构建 `BUILD SUCCEEDED`。
  - 既有基线无遗留测试失败；以下 4 项缺口均由本轮新增的窗口呈现路径离线回归用例首次暴露（先红后绿）。

### 1.2 先红后绿：新增用例暴露的 4 处窗口缺口与最小修复

| 对应条目 | 梳理暴露的窗口缺口（修复前失败现象） | 最小生产修复定位 |
| --- | --- | --- |
| **AC-02 显示与缩放** | 1. [DesktopWindowManager.swift](../../App/Flyn/DesktopWindowManager.swift) 的 `windowWillResize(_:to:)` 硬编码按初始静态 `entry.nativeSize` 锁定窗口尺寸，当输入横屏源帧（如 `1920 × 1080`）或动态变分辨率帧时，缩放窗口被错误锁回静态竖屏比例。<br>2. [DesktopWindowLayoutEngine.swift](../../Packages/FlynKit/Sources/DeviceCore/DesktopWindowLayoutEngine.swift) 的 `aspectLockedWindowSize` 在 `videoH < minimumVideoHeight` 且触及 `maxVideoW` 上界时仅截断宽度未回算高度（复现用例中 `1920 × 1080` 缩窗后视频区退化为 `280 × 180 pt`，交叉乘积差 `43,200 > 1,500`）。 | 1. 在 [OfflineWorkspaceController.swift](../../Packages/FlynKit/Sources/DeviceCore/OfflineWorkspaceController.swift) 新增 `effectiveVideoAspectRatio(for:displayedFrame:)`，优先读取当前显示帧/会话最新帧 `displayContentPixelSize.aspectRatio`，由 `computeDesktopLayout` 与 `DesktopWindowManager.windowWillResize` 共用。<br>2. 在 `DesktopWindowLayoutEngine.aspectLockedWindowSize` 触及 `maxVideoW` 截断时同步回算 `videoH = videoW / aspect`。 |
| **AC-03 设备切换** | 1. [OfflineWorkspaceController.swift](../../Packages/FlynKit/Sources/DeviceCore/OfflineWorkspaceController.swift) 在窗口从设备 A 切换到设备 B（`selectDeviceExplicitly` / `toggleSolo` / `toggleFocusMode`）时仅清空了新目标 B 的旧凭据，未清除原设备 A 在该窗口上的 `SurfaceBindingKey` 与 `activePresentation`，导致切到 B 后晚到的 A 帧回执仍被 `receivePresentationReceipt` 接受（返回 `true`）。<br>2. [DeviceMetalSurfaceView.swift](../../App/Flyn/DeviceMetalSurfaceView.swift) 的 `rebindIfNeeded` 切换到尚无首帧的新设备槽位时未立即触发清屏绘制。 | 1. 切换目标设备时同步对被换下的原设备 A 调用 `clearDevicePresentationForRebindSynchronously`，立即失效旧绑定与呈现凭据，拒绝 B 首帧前、后所有晚到的 A 回执。<br>2. `InteractiveMetalHostView.rebindIfNeeded` 在宿主窗口存在且新帧槽为空时立即触发一次 `mtkView.draw()` 清屏；[FrameSnapshot](../../Packages/FlynKit/Sources/DeviceCore/DeviceContracts.swift) 支持 `frameTag` 标记，[MetalVideoRenderer.swift](../../Packages/FlynKit/Sources/Media/MetalVideoRenderer.swift) 抽取共用 `encodeVideoPass` 并提供零 `NSWindow` 离屏纹理渲染核验。 |
| **AC-04 断线呈现** | 1. 原窗口仅在画外底部胶囊检查 `recoveryPhase == .disconnectedFrozen`，当底层 [DeviceSession.swift](../../Packages/FlynKit/Sources/DeviceCore/DeviceSession.swift) 发生连接/视频中断（`.interrupted` / `!isOnline`）时，工作区仍显示 `3 台就绪`，窗口无任何已断开提示。<br>2. 断线停帧时窗口视频区域无指明当前设备的断开提示，无障碍值仍报告点击计数，窗口标题未同步。 | 在 [OfflineWorkspaceController.swift](../../Packages/FlynKit/Sources/DeviceCore/OfflineWorkspaceController.swift) 新增单一真源 `DeviceWindowPresentationState` 与统一断线判定 `isDeviceDisconnected(_:)`，产出绑定当前设备身份的 `disconnectOverlayTitle`（如 `iPhone 15 Pro 已断开`）、`statusBadgeText`（`已断开`）、`windowTitle` 与强制可见短签，并直接接入 [WorkspaceView.swift](../../App/Flyn/WorkspaceView.swift) 与 [DesktopWindowManager.swift](../../App/Flyn/DesktopWindowManager.swift)。 |
| **AC-05 关闭重开** | 1. [LatestFrameSlot.swift](../../Packages/FlynKit/Sources/Media/LatestFrameSlot.swift) 在窗口关闭与重开时保留了关闭前的 `latest` 旧帧；重开窗口且新帧尚未到达时渲染器直接重绘旧帧，且 [OfflineWorkspaceController.swift](../../Packages/FlynKit/Sources/DeviceCore/OfflineWorkspaceController.swift) 因 `bindingGeneration` 递增将关闭前的旧 `frameID` 回执误判为重开后的有效呈现（返回 `true`）。<br>2. [WorkspaceViewModel.swift](../../App/Flyn/WorkspaceViewModel.swift) 关窗/重开未清理对应设备 `frameSlot`。 | 1. `LatestFrameSlot` 新增纯同步 `clearForWindowCloseOrReopen()`，清空 `latest` 并推进同代次最小帧号门槛 `minimumFrameIDInActiveGeneration`，拦截关窗前旧帧与在途迟到帧。<br>2. `OfflineWorkspaceController` 在 `closeDeviceWindow` / `reopenDeviceWindow` 记录重开帧号门槛，并在 `isFrameEligibleForCurrentWindowSession` 中严格核对当前会话 `SessionKey`（拒绝任何跨代次过期旧帧绕过重开门槛），拒绝重开前旧帧回执且在新帧到达前保持 `displayedFrame == nil`、`isAwaitingFreshFrame == true`；`WorkspaceViewModel` 在关窗、单窗重开与恢复全部窗口时同步调用清理。 |

## 2. 离线回归与无签名构建验证记录（已完成）

### 2.1 执行命令与整体结果（AC-01）

在工作树根目录按 [README.md](../../README.md) 与 [Makefile](../../Makefile) 现有入口执行：

```sh
# 1. 单独运行本单原生窗口离线回归套件
make test-flynkit FILTER=FLY004NativeWindowOfflineRegressionTests

# 2. 运行 FlynKit 全量离线单元测试 + macOS 原生应用无签名构建 + 原型与文档链接检查
make check
```

- **退出码**：全部命令退出码均为 `0`。
- **测试统计**：`Packages/FlynKit` 共 `147` 项测试（21 个 Suite）全部通过，`0` 失败（真机与桌面实窗门控入口保持显式禁用）；`xcodebuild` 无签名编译 `Flyn.app`（`platform=macOS,arch=arm64`，Debug）输出 `** BUILD SUCCEEDED **`。

### 2.2 分项观察点与离线断言结论（AC-02 ~ AC-05）

1. **AC-02 显示与缩放（6 个核心观察点 + 窗口尺寸边界锁定）**：
   - 分别向窗口呈现管线（`OfflineWorkspaceController` + `LatestFrameSlot` + `CoordinateMapper` + `MetalVideoRenderer`）输入已知尺寸的**横屏帧 `1920 × 1080`**（比例 `16:9`）与**竖屏帧 `1080 × 2340`**（比例 `6:13`），选取与两路源帧比例均不同的三档窗口可用区域，核对 `contentRect.width × srcH` 与 `contentRect.height × srcW`、1 pt 整点取整容差及 GPU 离屏光栅化纹理边界（内容区为源帧标记像素，letterbox/pillarbox 留白区为清屏底色且点击返回 `.outOfBounds`）：

| 观察点 | 源帧类型与尺寸（px） | 窗口可用区域（pt） | 实际画面显示矩形（pt） | 1 pt 整点取整尺寸（pt） | 宽高比与像素边界核对结论 |
| --- | --- | --- | --- | --- | --- |
| 1 | 横屏帧 `1920 × 1080` | 初显 `900 × 700` | `900.00 × 506.25` | `900 × 506` | 连续交叉乘积差 `0.00`；整点差 `480.0 ≤ 1500.0`；上下留白清屏且拒点，通过 |
| 2 | 横屏帧 `1920 × 1080` | 放大 `1400 × 1050` | `1400.00 × 787.50` | `1400 × 788` | 连续交叉乘积差 `0.00`；整点差 `960.0 ≤ 1500.0`；上下留白清屏且拒点，通过 |
| 3 | 横屏帧 `1920 × 1080` | 缩小 `420 × 350` | `420.00 × 236.25` | `420 × 236` | 连续交叉乘积差 `0.00`；整点差 `480.0 ≤ 1500.0`；上下留白清屏且拒点，通过 |
| 4 | 竖屏帧 `1080 × 2340` | 初显 `900 × 700` | `323.08 × 700.00` | `323 × 700` | 连续交叉乘积差 `< 1e-4`；整点差 `180.0 ≤ 1710.0`；左右留白清屏且拒点，通过 |
| 5 | 竖屏帧 `1080 × 2340` | 放大 `1400 × 1050` | `484.62 × 1050.00` | `485 × 1050` | 连续交叉乘积差 `< 1e-4`；整点差 `900.0 ≤ 1710.0`；左右留白清屏且拒点，通过 |
| 6 | 竖屏帧 `1080 × 2340` | 缩小 `420 × 350` | `161.54 × 350.00` | `162 × 350` | 连续交叉乘积差 `< 1e-4`；整点差 `1080.0 ≤ 1710.0`；左右留白清屏且拒点，通过 |

   - 另核对 `DesktopWindowLayoutEngine.aspectLockedWindowSize` 在横竖源帧放大、缩小及 `maxBounds = 280 × 680` 受限钳位下的 `videoRectInWindow`，交叉乘积差均在 `0.5 × (srcW + srcH)` 的 1 pt 取整容差内。

2. **AC-03 设备切换（A → B，暂缓 B 首帧 + B 首帧前后 A 旧帧晚到）**：
   - 步骤 ① 显示设备 A（`MARK-A#1`）：渲染器可见快照为 `devA.id` / `MARK-A#1`，GPU 纹理中心采样匹配 A 首帧蓝色标记。
   - 步骤 ② 切换至设备 B 并扣住 B 首帧：A 的旧窗口绑定立即清空（`currentSurfaceBinding(for: A) == nil`），渲染器可见快照变为 `nil`，GPU 纹理输出纯清屏底色（A 画面已消失）。
   - 步骤 ③ B 首帧到达前注入晚到旧帧 `MARK-A-LATE-PRE-B#2` 及旧窗口回执：回执被拒绝（`false`），渲染器可见快照仍为 `nil`，GPU 纹理保持清屏底色（零 A 回显）。
   - 步骤 ④ 释放 B 首帧 `MARK-B#1`：回执被接受（`true`），渲染器可见快照变为 `devB.id` / `MARK-B#1`，GPU 纹理呈现 B 绿色标记。
   - 步骤 ⑤ B 首帧到达后再次注入晚到旧帧 `MARK-A-LATE-POST-B#3` 及旧窗口回执：回执被拒绝（`false`），窗口持续显示 B 的 `MARK-B#1` 与 B 绿色标记（零 A 回显）。

3. **AC-04 当前设备断线状态呈现**：
   - 在当前选定且已呈现 `MARK-A#1` 的设备 A（`iPhone 15 Pro`）触发模拟断线（同时在关闭常规名称签 `areCaptionsVisible == false` 的严苛条件下）：`DeviceWindowPresentationState` 立即更新为 `connectionState == .disconnected`、`showsDisconnectedOverlay == true`、`disconnectOverlayTitle == "iPhone 15 Pro 已断开"`、`statusBadgeText == "已断开"`、`windowTitle == "Flyn · iPhone 15 Pro（已断开）"`、`isCaptionPillForcedVisible == true`，全局输入权同步撤销；未断线的设备 B 与仅投屏 C 窗口保持 `showsDisconnectedOverlay == false`。
   - 对已呈现 `MARK-B#1` 的设备 B（`Pixel 9 Pro`）触发底层 `DeviceSession.invalidateSessionAndBeginReconnect`：B 窗口同样呈现 `disconnectOverlayTitle == "Pixel 9 Pro 已断开"` 与断开原因 `USB 传输连接已断开`。

4. **AC-05 关闭并重开同一设备窗口**：
   - 步骤 ① 设备 A 独立窗口显示 `MARK-A-OLD#10`（红色旧标记），核对 `displayedFrame?.frameTag == "MARK-A-OLD#10"`。
   - 步骤 ② 关闭设备 A 窗口：窗口状态关闭，帧槽清空，会话代次保持连续不重置。
   - 步骤 ③ 重开设备 A 窗口并重绑画布、主动扣住新帧：首次呈现 `slotA.readLatest() == nil`、`displayedFrame == nil`、`isAwaitingFreshFrame == true`，GPU 纹理输出纯清屏底色（无关闭前红色旧画面）；注入关窗前旧帧 `MARK-A-OLD#10` 与旧帧回执均被拒绝（`false`）。
   - 步骤 ④ 释放本次新帧 `MARK-A-NEW#11`（青绿色新标记）：窗口立即呈现 `displayedFrame?.frameTag == "MARK-A-NEW#11"`、`isAwaitingFreshFrame == false`，GPU 纹理呈现本次青绿色新标记。

---

## 3. 必须在桌面观察的实窗验收用例（AC-06 · 全部待执行）

> [!IMPORTANT]
> 以下 4 项实窗观察用例用于检验真实 macOS WindowServer、`NSWindow`、`NSHostingController` 与 `CAMetalLayer` 上屏合成表现（离线回归无法排除实窗合成瞬态闪帧或圆角阴影裁切）。**当前状态全部为「待执行」**；本轮严守离线与桌面安全红线，仅制定和审阅用例，未启动桌面实窗或任何键鼠自动化。后续由人工在授权桌面环境逐项执行并归档脱敏证据。

### 实窗用例 ①：显示与缩放（状态：待执行）

- **目标**：在真实 macOS 桌面上确认原生窗口首次显示及手动放大、缩小后，已知尺寸的横屏画面与竖屏画面均严格保持各自源帧宽高比，无拉伸、挤压或二次缩放裁切。
- **前置条件**：无签名构建 `Flyn.app` 在离线演示或受控回放夹具下启动，分别准备已知像素尺寸的竖屏源帧（如演示 A `590 × 1278` 或 `1080 × 2340`，含四角边界与正圆/网格几何参照标记）和横屏源帧（旋转 90° 后的 `1278 × 590` 或原生横屏 `1920 × 1080`）。
- **操作步骤与关键观察时点**：
  1. **竖屏初显观察点**：启动后在初始桌面窗口排布稳定时，观察竖屏设备窗口画面边界与底部 `30 pt` 画外拖窗短签区。
  2. **竖屏放大观察点**：用鼠标拖拽该竖屏设备窗口边缘将其放大（如放大至约 `110%–130%`），松手稳定后观察画面贴合与比例。
  3. **竖屏缩小观察点**：拖拽同一竖屏窗口边缘将其缩小（如缩小至约 `75%–80%` 及接近最小高度边界），松手稳定后观察画面是否完整铺满视频视口、有无内缩黑框或边缘裁切。
  4. **横屏初显观察点**：切换或旋转为已知尺寸的横屏源帧，在横屏窗口首次呈现稳定时观察画面长宽比例与几何参照图形。
  5. **横屏放大观察点**：拖拽横屏窗口边缘放大，松手稳定后观察画面比例与四角参照标记。
  6. **横屏缩小观察点**：拖拽横屏窗口边缘缩小，松手稳定后观察画面比例、留白（若有）及底部短签区是否无重叠。
- **可判定的预期结果**：
  - 横屏、竖屏在初显、放大、缩小共 6 个时点的实际可见画面内容矩形宽高比均与对应源帧像素宽高比一致（画面内正圆不变椭圆，按窗口点尺寸度量的画面宽高比偏差仅在 `±1 pt` 像素取整范围内）。
  - 四角参照标记完整可见、无 `80%` 二次缩小黑框或 `105%` 边缘裁切；视频区域与底部 `30 pt` 画外名签区零交集。
- **取证要求（截图组）**：
  - 采集完整 **6 张静态实窗截图组**（竖屏初显 / 放大 / 缩小各 1 张，横屏初显 / 放大 / 缩小各 1 张）。
  - 每张截图须同时清晰呈现：**① 源帧分辨率信息（可通过开启 Option 精准坐标 HUD、截图预览元数据或画面内源尺寸标记对照）；② 窗口可用区域与周围真实桌面背景边界；③ 完整的四边画面边界与四角几何标记**，以便逐张测量画面矩形像素宽高并与源尺寸核对。

### 实窗用例 ②：设备切换（状态：待执行）

- **目标**：在真实桌面窗口中确认从设备 A 切换到设备 B 时，等待 B 首帧期间不残留 A 画面，且在 B 首帧到达前、到达后即使 A 的旧帧晚到也绝不回显 A，B 首帧到达后稳定显示 B。
- **前置条件**：在单窗口画布切换视图（单机 / 聚焦主窗或受控切换回放模式）下准备模拟设备 A 与模拟设备 B，画面内渲染肉眼可一眼区分的设备标识与递增帧标记（如 `WM-A #n` 与 `WM-B #n`），并启用可控帧释放开关以暂缓 B 首帧及触发 A 迟到旧帧。
- **操作步骤与关键观察时点**：
  1. **切换前基线时点**：先在窗口稳定显示设备 A 画面，确认设备标识 `WM-A` 与当前帧标记清晰可见。
  2. **切至 B 并暂缓 B 首帧时点**：执行切换目标至设备 B，同时扣住（暂缓）B 首帧交付；紧盯切换瞬间与等待首帧期间窗口画布内容。
  3. **B 首帧前 A 晚到时点**：在 B 首帧仍未释放期间，触发一次设备 A 旧帧晚到事件，观察窗口画布是否出现任何 A 画面闪现。
  4. **释放 B 首帧时点**：释放设备 B 首帧，观察窗口首次出现 B 画面的瞬间及稳定态。
  5. **B 首帧后 A 晚到时点**：在窗口已稳定显示设备 B 画面后，再次触发设备 A 旧帧晚到事件，观察窗口是否发生闪回或抖动。
- **可判定的预期结果**：
  - 切至 B 后的等待首帧时段内，窗口画布立即清除 A 的画面（呈深色清屏等待态），无 A 的残影停留在画布上。
  - B 首帧到达前与到达后两次 A 旧帧晚到时段内，窗口均 `0` 帧回显 A 画面。
  - B 首帧释放后，窗口准确呈现 `WM-B` 画面与帧标记，并持续稳定保持 B。
- **取证要求（连续录屏）**：
  - 采集 **1 段不剪辑的连续桌面录屏**（建议 `60 fps` 原生屏幕录制），严禁用单张最终截图代替。
  - 录屏画面必须同框包含：**① 控制台或窗口上的目标设备选中标识；② 画布内的设备水印与帧次标记（`WM-A #…` / `WM-B #…`）；③ 切换前显示 A、切 B 后等待首帧、B 首帧前 A 迟到帧触发时段、B 首帧上屏瞬间及 B 首帧后 A 迟到帧触发时段的完整连续时间轴**，供逐帧抽查有无单帧残影或闪回。

### 实窗用例 ③：断线（状态：待执行）

- **目标**：在真实桌面上确认当前正在显示画面的设备发生断线后，窗口自身向用户呈现清晰可辨认、且与该设备身份一一对应的「已断开」提示，不依赖外部日志或仅靠总数变化猜测。
- **前置条件**：启动 `Flyn.app` 离线多窗口工作区，至少两台设备窗口（如 `iPhone 15 Pro` 与 `Pixel 9 Pro`）均已正常显示动态模拟画面；选中当前目标设备（覆盖常规隐藏画外名签 `tag` 关闭态与开启态）。
- **操作步骤与关键观察时点**：
  1. **断线前正常显示时点**：观察并确认当前目标设备窗口正在显示正常画面、设备短签身份及控制台在线状态（`3 台就绪`）。
  2. **触发当前设备断线时点**：通过设备窗右键菜单「模拟断线」或控制台断线按钮触发当前设备断线，立即观察该设备窗口画面中央、画外底部短签胶囊、控制台对应设备行及未断线邻窗的变化。
- **可判定的预期结果**：
  - 断线的当前设备窗口画面中央立即出现磨砂断开提示卡，标题明确指明该设备名称与断开状态（如 `iPhone 15 Pro 已断开` 或 `Pixel 9 Pro 已断开`）及断开说明。
  - 即使此前关闭了常规显名，该断线窗口的画外底部胶囊也强制显现红点、设备名称与 `已断开` 标签；若该设备原为全局输入目标，输入目标指示箭头立即撤销。
  - 其余未断线设备窗口画面继续流畅播放，不出现断开遮罩或位置跳动。
- **取证要求（前后对照截图组）**：
  - 采集同机位 **断线前、断线后共 2 张实窗对照截图**（同框包含当前设备窗口、至少 1 个未断线对照设备窗口与右侧控制台）。
  - 前后两张截图必须能通过窗口位置、画面内容与设备名称清楚对应到**同一台目标设备**，且断线后截图中该设备窗口的 `「<设备名> 已断开」` 画面提示卡与底部 `已断开` 状态胶囊清晰可读。

### 实窗用例 ④：关闭重开（状态：待执行）

- **目标**：在真实桌面合成环境下确认关闭同一台设备的窗口并重新打开后，新帧到达前的首次窗口重现绝不闪现关闭前的旧标记画面，新帧到达后立即显示本次新画面。
- **前置条件**：同一模拟设备（如设备 A `iPhone 15 Pro`）开启可区分前后轮次的显著帧标记（关闭前显示旧标记如 `OLD #10` 或特定色块/点按回显计数，重开后新帧携带新标记如 `NEW #11`），并支持在重开窗口时暂缓 `1–2 秒` 再释放新帧以便肉眼与录屏捕捉首次重现帧。
- **操作步骤与关键观察时点**：
  1. **关闭前旧标记显示时点**：确认目标设备窗口清晰显示带旧标记的画面。
  2. **关闭窗口时点**：通过设备窗右键菜单「关闭此设备窗口」关闭该窗口，确认该设备窗口从桌面完全消失、控制台显示可恢复提示及恢复计数徽标。
  3. **重开窗口并扣住新帧（首次重现）时点**：在扣住新帧的状态下，从控制台点击该设备或「恢复已关闭设备窗口」重开同一设备窗口，重点观察**窗口重现于桌面的第 1 帧至等待新帧整个时段**。
  4. **释放新帧上屏时点**：释放带新标记的新帧，观察窗口从清屏等待态切换至新标记画面的过程。
- **可判定的预期结果**：
  - 窗口关闭后从桌面干净移除；重开窗口首次出现在桌面上及等待新帧到达期间，视频区域呈干净深色清屏背景，**零帧闪现或残留关闭前的旧标记画面**。
  - 新帧释放后，窗口平滑呈现本次新标记画面，且会话累计计数与其他已打开设备窗口全程不受干扰。
- **取证要求（连续录屏）**：
  - 采集 **1 段不剪辑的连续桌面录屏**（建议 `60 fps`），全程不断录。
  - 录屏必须完整覆盖四个连续阶段：**① 关闭前窗口显示旧标记画面；② 窗口关闭消失；③ 窗口重新出现在桌面并处于等待首帧的清屏时段（逐帧核验重现首帧无旧画面闪帧）；④ 新标记画面到达并稳定显示**。
