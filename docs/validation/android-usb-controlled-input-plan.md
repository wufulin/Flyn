# Android USB 有控输入与 5×5 坐标准确度验证方案

**当前状态：已完成离线代码/单测准备，并在用户明确授权后于 `2026-12-15` 在 `PMW110` 上完成 T0–T9 全量真机无头实测（全部通过），脱敏实测报告见 [2026-12-15-android-usb-control.md](2026-12-15-android-usb-control.md)。** 本方案保留作为复测与后续回归的操作规程。

[技术验证进度](README.md) · [开发方案 · Android 主线](../macos-development-plan.md#android-主线) · [验收口径](../macos-development-plan.md#验收口径) · [架构说明](../architecture.md) · [术语表](../glossary.md) · [ADR 0004](../decisions/0004-adb-server-strategy.md) · [ADR 0005](../decisions/0005-process-supervision.md) · [ADR 0006](../decisions/0006-concurrency-model.md)

## 1. 基线核对与验证边界

### 1.1 前置只读首屏基线（来自 `validate/android-usb-first-frame`）

- **代码基线**：本工作树基于 `56f47b9`（分支 `t3/82de65f0`）；前置只读首屏记录位于 `validate/android-usb-first-frame`（核对期间由原分支完成提交 `e8a1ca8`，本会话未对其他工作树做任何修改）。
- **已验证真机环境（脱敏）**：
  - 唯一授权 USB Android 真机：`PMW110`，Android `17`（API `37`），物理分辨率 `1272 × 2768`，`560 dpi`。
  - 主机工具：Apple Silicon（`arm64`）、macOS `26.7.3`、Xcode `27.2`、Swift `6.4.2`、`adb 1.0.41 / 37.0.1`、`scrcpy 5.0.1`（`scrcpy-server` SHA-256 `764eb6f79811d5211fe9df341120882ba9994c7a61b897d7bf3fb662e53bc536`）。
  - 前置结果：5/5 轮只读（`control=false`）H.264 `496 × 1080` 首帧解码通过（建连中位 `492.7 ms`、首帧解码中位 `195.9 ms`、`0` 解码错），退出后本会话 `adb reverse` 与宿主机子进程残留均为 `0`，共享 `adb server` 未重启。
- **已知前置风险提醒**：`scrcpy-server` 在 `cleanup=true` 下存在 `< 1 s` 的设备侧异步退出与临时 jar 删除尾延迟；多轮串行复测之间须留足 ≥ 1.5 s 间隔或在设备侧进程收敛后再启下一轮。

### 1.2 验证层级严格区分

| 层级 | 状态 | 覆盖内容 | 不能替代 |
| --- | --- | --- | --- |
| **离线单测与回环模拟** | **已完成（本工作树）** | `ScrcpyControlEncoder` / `ScrcpyControlDecoder`、`InputRouter` + `DeviceInputExecutor` + `ScrcpySessionDriver(isViewOnly: false)` 回环、点按/长按/四向滑动/Home/返回、流中旋转 `496×1080 ↔ 1080×496` 自动取消在途手势、5 × 5 × 3 映射与留白拒点、双门控拦截 | 真实手机注入权限、真机触摸屏/系统导航行为、实测延迟与误差 |
| **客户端核心层无头真机有控验证** | **待用户明确授权后执行** | `ScrcpySessionDriver(isViewOnly: false)` 直连 `PMW110`，在无敏感测试页上实测点按、长按、滑动、Home/返回、流中旋转及横竖屏 5 × 5 坐标准确度 | 原生 AppKit 实窗 Metal 上屏呈现实测、双机隔离、无线调试 |
| **桌面实窗呈现与正式验收** | **待测** | 独立无边框 `NSWindow` + Metal `MTLDrawable.presentedTime` 上屏首帧/回显与 20 次正式建连样本 | 无 |

## 2. 本工作树已完成的前置代码与工具准备

1. **可控输入协议与能力矩阵补齐**：
   - [DeviceContracts.swift](../../Packages/FlynKit/Sources/DeviceCore/DeviceContracts.swift)：新增 `CapabilityName.back`、`InputAction.back` 与 `Capabilities.androidTouchOnly(...)`；保留 iPhone 默认 `Capabilities.touchOnly()` 不开放通用返回键（符合「iPhone 不提供虚构的通用返回键」），Android `control=true` 开放 `tap`/`drag`/`hold`/`home`/`back` 而继续禁用 `keyboard`/`text`，`viewOnly` 全量阻断。
   - [ScrcpyProtocol.swift](../../Packages/FlynKit/Sources/AndroidBridge/ScrcpyProtocol.swift)：触控默认使用 `POINTER_ID_GENERIC_FINGER`（`-2`，`actionButton=0`、`buttons=0`）以注入标准 Android 触摸屏单指事件（`SOURCE_TOUCHSCREEN` / `TOOL_TYPE_FINGER`）；返回键编码为标准 14 字节 `INJECT_KEYCODE(AKEYCODE_BACK=4)`（**显式不使用 `BACK_OR_SCREEN_ON`**，守住锁屏不误唤醒红线）；新增 `ScrcpyControlDecoder` 用于逐字节核验控制帧。
   - [InputCriticalSection.swift](../../Packages/FlynKit/Sources/DeviceCore/InputCriticalSection.swift)：在 `ActiveGestureState` 记录最近触控像素坐标与有效视频尺寸，撤权、旋转或拖出有效画面松手触发 `.touchCancel` 时均携带原方向真实分辨率（如 `496 × 1080`），避免退化为 `1 × 1` 被 `scrcpy-server` 的 `PositionMapper` 静默丢弃。
   - [ScrcpySessionDriver.swift](../../Packages/FlynKit/Sources/AndroidBridge/ScrcpySessionDriver.swift) 与 [VideoToolboxDecoder.swift](../../Packages/FlynKit/Sources/Media/VideoToolboxDecoder.swift)：加固流中旋转（`.sessionSizeChanged`）与 `setViewOnly` 切换：① 收到尺寸变化时在 `permitBox` 临界区内同步取消在途手势并将 `videoReady` 置 `false` 冻结过渡期输入，直到 `VideoToolboxDecoder` 真正解出新方向像素帧进入 `LatestFrameSlot` 后才经单一 FIFO `AsyncStream` 开放新坐标系；② 切仅投屏递增代次时同步推进解码器与帧槽位水位线，保持视频持续硬解不冻结；③ 控制套接字启用 `SO_NOSIGPIPE` 与发送超时并在 `fdLock` 内安全写入。
2. **有控动作编排、5 × 5 精度评估与双门控**：
   - [AndroidControlValidation.swift](../../Packages/FlynKit/Sources/AndroidBridge/AndroidControlValidation.swift)：提供 `AndroidControlSequencer`（全链路经 `InputRouter` + 同步临界区下发，长按 750 ms 与滑动步进等待严格位于锁外，满足 ADR 0006；任务取消或滑动越界时自动补发 `ACTION_CANCEL` 避免真机残留按下态）、`CoordinateAccuracyGrid.standard5x5`（`[0.10, 0.30, 0.50, 0.70, 0.90]`，9 个内部点 + 16 个边缘点）、`CoordinateAccuracyEvaluator`（分别输出总体/内部/边缘点 P50/P95/Max 像素与短边百分比误差）及 `AndroidLiveControlGate`（强制三要素门控与回环 URL/脱敏指纹格式校验，并在 [Makefile](../../Makefile) 的 `test-flynkit` 中显式清除三项环境变量，与 `FLYN_LIVE_ANDROID_SMOKE` 彻底隔离）。
3. **无敏感内容本地测试页与回环采集脚本（仅落盘，未启动）**：
   - [touch-grid.html](../../scripts/android-control-validation/touch-grid.html)：零外链、零个人信息测试页，禁用长按菜单/选字/下拉刷新，绘制 5 × 5 目标点与动态色块，采集 `pointerdown`/`pointermove`/`pointerup`/`pointercancel`（含 `pointerType`、归一化 `(u, v)`、接触时长与位移）、`visibilitychange`（Home 判定）及带双层哨兵历史栈且同步补压的 `popstate`（安全验证返回键而不退出标签页）。
   - [collector.mjs](../../scripts/android-control-validation/collector.mjs)：仅监听 `127.0.0.1` 的零依赖 Node.js 采集器，提供 `/api/status` 前台可见性与页面标记心跳核验（`FLYN-ANDROID-CONTROL-TEST-V1`），绝不主动调用 `adb`。
4. **全量离线回归与默认关闭的真机入口**：
   - [AndroidControlledInputOfflineTests.swift](../../Packages/FlynKit/Tests/AndroidBridgeTests/AndroidControlledInputOfflineTests.swift)：覆盖协议编解码、点按、750 ms 长按、四向滑动、Home/返回、中途切仅投屏撤权与视频不冻结、拖出画面/任务取消/滑动越界有效尺寸 `ACTION_CANCEL`、流中旋转 `496×1080 ↔ 1080×496`（含新关键帧到达前同步冻结）与 150 次 5 × 5 离线映射验收；真机入口 `liveControlledAndroidInputValidationPreflightAndHarness` 默认关闭，所有前置门禁均采用 `try #require` 强制中止。

## 3. 真机有控输入测试矩阵与通过线（待授权后执行）

仅在获得用户明确授权并确认测试页位于 `PMW110` 前台后，按以下顺序串行独占执行：

| 序号 | 测试项 | 计划样本与动作参数 | 设备侧核验方式 | 建议通过线 |
| --- | --- | --- | --- | --- |
| T1 | **安全预检与单点探针** | 1 次中心点按（`u=0.5, v=0.5`，接触 `60 ms`）+ 验证 `INJECT_EVENTS` 权限 | 测试页收到 `pointerdown` + `pointerup`（`pointerType="touch"`），色块变化 | `1/1` 收到回读；若报安全调试权限不足（如 ColorOS/MIUI 额外开关），记录精确错误并立即止步，保持视频只读可用 |
| T2 | **单指点按（Tap）** | 竖屏 20 次（覆盖中心与多点，接触 `60 ms`） | 测试页逐次记录 `pointerdown`→`pointerup`、接触时长 `< 300 ms`、起止位移 `< 5 px` | `20/20` 通过，无丢失、无双击误触发 |
| T3 | **单指长按（Long Press）** | 竖屏 20 次（停留 `750 ms`，不移动） | 测试页记录接触时长 `500–1400 ms`（目标约 `750 ms`）、位移 `< 5 px`、未弹出系统菜单 | `20/20` 通过；另补 1 次中途切仅投屏验证无泄漏抬起 |
| T4 | **单指滑动（Swipe）** | 竖屏上/下/左/右各 5 次（共 20 次，`12` 步、总时长 `360 ms`，跨度约 `45%` 视口） | 测试页记录方向、位移、连续 `pointermove` 样本数 `≥ 6`、总时长 `100–900 ms` | `20/20` 方向与起止点一致，无中途断触 |
| T5 | **返回键（Back）** | 10–20 次 `InputAction.back`（`INJECT_KEYCODE 4`） | 测试页哨兵历史栈捕获 `popstate` (`kind="back"`)，标签页不关闭、不退回其他个人应用 | `100%` 捕获 `back` 事件，且 0 次触发非目标页面操作 |
| T6 | **Home 键（Home）** | 10 次 `InputAction.home`（`INJECT_KEYCODE 3`），每次人工或约定命令拉回测试页后再测下一次 | 测试页记录 `visibilitychange -> hidden`，且 `adb shell dumpsys` 仅脱敏核对前台切换状态（不保存桌面截图/敏感信息） | `10/10` 切回主屏且可干净返回测试页 |
| T7 | **流中旋转（In-Stream Rotation）** | 在同一会话内执行 竖屏 → 横屏 → 竖屏（至少 3 轮），其中 1 轮在拖动按下态触发旋转 | 核对 `ScrcpyStreamDemuxer` 收到 `.sessionSizeChanged`、`VideoToolboxDecoder` `decodeErrors == 0`、`geometryID` 单调递增、在途手势收到原尺寸 `ACTION_CANCEL` 且横屏后续点击命中 | 旋转前后均 `0` 解码错、`0` 跨方向手势泄漏、横竖屏坐标切换准确 |
| T8 | **5 × 5 坐标准确度** | 竖屏与横屏各测 `5 × 5` 网格（`[0.10, 0.30, 0.50, 0.70, 0.90]`）每点 3 次（单方向 75 次，合计 150 次）+ 每方向 8 次留白/黑边越界点 | 将测试页上报 `(u, v)` 换算至有效画面像素（需先记录浏览器地址栏/状态栏与全屏偏移，不硬编码），由 `CoordinateAccuracyEvaluator` 分列计算总体、9 内部点与 16 边缘点误差 | 留白误发 `0`；总体误差 `P95 ≤ 有效画面短边 1%`（`496 × 1080` 下 `≤ 4.96 px`）；边缘点误差单列报告 |
| T9 | **退出清理与共享 ADB 零干扰** | 每轮结束后校验 | 核对 `stopReport.reverseRemoved == true`、`adb reverse --list` 无本会话残留、宿主机 `pgrep -fl scrcpy` 为空、共享 `adb` PID 未变、1–2 秒后设备侧无残留进程与临时 jar | 本会话残留 `0`、共享 `adb server` 重启 `0` |

## 4. 安全红线与中止条件

1. **禁止未授权输入**：在用户明确回复授权并指定/打开无敏感测试页之前，**严禁**执行任何会向 `PMW110` 发送触控或按键的命令。
2. **前台核验与随时中止**：测试开始前须确认测试页 `/api/status` 返回 `ready=true, visible=true`；如测试过程中发生锁屏、通知弹窗遮挡、意外跳离测试页或 `INJECT_EVENTS` 权限拒绝，立即调用 `driver.stop()` 停止输入并记录故障现场（脱敏）。
3. **禁止破坏共享状态**：严禁执行 `adb kill-server`、`adb reverse --remove-all` 或清除真机调试授权；清理测试页端口映射时仅移除本轮创建的单个 `tcp:<port>` 规则。
4. **隐私与脱敏**：不记录真实序列号、不保存手机真实画面截图/录屏、不打开含个人信息的系统设置/聊天/桌面敏感页；测试结束后将脱敏指标写入新的 `docs/validation/YYYY-MM-DD-android-usb-control.md` 并同步更新[技术验证进度表](README.md)和[开发方案验证进度](../macos-development-plan.md#验证进度)。

## 5. 执行真机阶段前需用户提供的具体条件

在正式发送任何真实触控/按键到 `PMW110` 之前，请用户确认并提供以下 6 项条件：

1. **明确操作授权**：书面确认允许本会话以 `control=true` 向 `PMW110` 注入点按、长按、滑动、Home 与返回事件（并确认手机上无未保存的敏感工作内容）。
2. **指定并打开无敏感测试页**：确认使用本工作树准备的本地测试页 [touch-grid.html](../../scripts/android-control-validation/touch-grid.html)（经单会话 `adb reverse tcp:18765 tcp:18765` 在手机浏览器访问 `http://127.0.0.1:18765/`，建议进入全屏/沉浸模式以消除浏览器地址栏偏移），或由用户指定其他无敏感内容测试页及回报方式。
3. **解锁与屏幕常亮状态**：确认 `PMW110` 已解锁、亮屏、保持 USB 单机独占连接（且未与其他会话并行占用 `PMW110`），建议临时关闭自动息屏或保持操作者在场。
4. **USB 调试输入权限确认**：部分 Android 定制系统（如 ColorOS/OnePlus/OPPO、MIUI/HyperOS）在开发者选项中除「USB 调试」外，可能还需开启「USB 调试（安全设置）/ 禁止权限监控」才能允许 `scrcpy` 注入触控与按键；请确认当前权限状态，或在 T1 单点探针若报 `INJECT_EVENTS` 拒绝时现场开启。
5. **旋转测试方式确认**：确认流中旋转（T7）与横屏 5 × 5（T8）时，是由操作者在场开启系统自动旋转并物理横持手机，还是允许在测试页阶段使用 `adb shell settings` 临时控制方向（并在结束后恢复原设置）。
6. **Home 键（T6）核验范围确认**：确认允许发送 `AKEYCODE_HOME` 切回主屏（会短暂离开测试页，需确认主屏无敏感隐私信息且约定每轮回到测试页的方式；若希望先只测测试页内不离开当前页的 T1–T5 + T7–T8，可先跳过 T6 并单列为待测）。
