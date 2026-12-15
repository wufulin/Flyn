# Android USB 有控输入、流中旋转与 5×5 坐标准确度实测

**2026-12-15，在获得用户明确授权后，在单台 USB 已授权 Android 真机（`PMW110`，Android 17）上经 `FlynKit` 原生核心路径（`InputRouter` → `DeviceInputExecutor` → `ScrcpySessionDriver(control=true)`）完成点按、长按、四向滑动、返回、Home、流中旋转及横竖屏 5 × 5 坐标准确度全量无头客户端集成实测。** 最终完整复测一轮全通过（`80.245 s`，累计硬件解码 `3,303` 帧、`0` 解码错）：点按 `20/20`、750 ms 长按 `20/20`（另含中途切仅投屏撤权阻断 `1/1`）、四向滑动 `20/20`、返回 `10/10`、Home `10/10`、流中旋转 `3/3`（含拖动中旋转拦截旧手势）、竖屏 5 × 5 × 3 命中 `75/75`（总体 P95 `1.14 px` / 有效短边 `0.229%`，边缘点最大 `1.18 px`，留白误发 `0`）、横屏 5 × 5 × 3 命中 `75/75`（总体 P95 `1.76 px` / 有效短边 `0.356%`，边缘点最大 `1.77 px`，留白误发 `0`），退出后共享 `adb` 未重启、本会话端口转发与进程残留均为 `0`。实测中途同步捕获并修复了 `LatestFrameSlot` 在高频帧发布后解绑回调触发 Swift 6 重抽象 thunk 栈溢出（`SIGBUS`）的真实缺陷。本轮仍属**客户端核心层无头集成验证**（未经过 AppKit 桌面实窗与 Metal 上屏），不替代桌面实窗呈现实测、20 次正式建连样本或双机/无线验证。

[技术验证进度](README.md) · [有控输入验证方案](android-usb-controlled-input-plan.md) · [开发方案 · Android 主线](../macos-development-plan.md#android-主线) · [验收口径](../macos-development-plan.md#验收口径) · [ADR 0004](../decisions/0004-adb-server-strategy.md) · [ADR 0005](../decisions/0005-process-supervision.md) · [ADR 0006](../decisions/0006-concurrency-model.md)

## 环境与基线

- **日期与时间**：北京时间 `2026-12-15 22:09–22:49`（CST）。
- **代码基线**：分支 `t3/82de65f0`（基于 `56f47b9`，承接 `validate/android-usb-first-frame` `e8a1ca8` 的只读首屏基线；本轮含 [ScrcpyProtocol.swift](../../Packages/FlynKit/Sources/AndroidBridge/ScrcpyProtocol.swift)、[ScrcpySessionDriver.swift](../../Packages/FlynKit/Sources/AndroidBridge/ScrcpySessionDriver.swift)、[AndroidControlValidation.swift](../../Packages/FlynKit/Sources/AndroidBridge/AndroidControlValidation.swift)、[InputCriticalSection.swift](../../Packages/FlynKit/Sources/DeviceCore/InputCriticalSection.swift) 与 [LatestFrameSlot.swift](../../Packages/FlynKit/Sources/Media/LatestFrameSlot.swift) 改动）。
- **主机与工具**：
  - Apple Silicon（`arm64`）、macOS `26.7.3`、Xcode `27.2`、Apple Swift `6.4.2`。
  - `adb`：`1.0.41` / `37.0.1-15733141`（共享 `adb` 守护进程 PID 全程保持 `4564`，未重启）。
  - `scrcpy`：`5.0.1`（`control=true`、`video=true`、`audio=false`、`max_size=1080`、`max_fps=60`、`cleanup=true`）。
- **测试设备与测试页（脱敏）**：
  - 唯一授权 USB Android 真机：`PMW110`（脱敏指纹 `dev-dd5870cf`），Android `17`（API `37`），物理屏 `1272 × 2768`，`560 dpi`（`dpr = 3.5`），原始旋转设置 `accelerometer_rotation=1`、`user_rotation=0`（测后完整恢复）。
  - 无敏感本地测试页：[touch-grid.html](../../scripts/android-control-validation/touch-grid.html) + 本地回环采集器 [collector.mjs](../../scripts/android-control-validation/collector.mjs)（监听 `127.0.0.1:18765`，经单会话 `adb reverse tcp:18765 tcp:18765` 在系统自带浏览器 `com.heytap.browser` 打开，零外部网络请求、不保存屏幕画面）。

## 方法与过程记录（保留全部失败与复测）

所有触控与按键均经 `InputRouter` → `DeviceInputExecutor`（同步临界区）→ `ScrcpyInputTransport`（`POINTER_ID_GENERIC_FINGER = -2`、`INJECT_KEYCODE` Home=`3` / Back=`4`）下发，由手机侧浏览器捕获真实 `PointerEvent` / `popstate` / `visibilitychange` 事件经本地回环上报核验，仅下发成功不计通过。测试页有效区坐标通过每方向 2 点动态校准换算到视频像素空间，不硬编码浏览器栏偏移。

### 中途暴露的真实问题与复测记录（保留原结果）

| 轮次 | 场景与范围 | 结果 | 发现的真实问题与处理 |
| --- | --- | --- | --- |
| 探针 T1 | 单点中心探针（`liveControlledAndroidInputValidationPreflightAndHarness`） | **通过（1/1，`1.425 s`）** | 确认 `PMW110` 具备 `INJECT_EVENTS` 权限且识别为 `pointerType="touch"`；同时观察到常规浏览态顶部栏偏移约 `353` 物理像素（`100.86 CSS px`） |
| 第 1 轮全量 | 全屏态（`?autofullscreen=1`，`364×791`） | **中断（`121.1 s`）** | T2 点按 `20/20`、T3 长按 `20/20`（含中途切仅投屏阻断）通过；T4 滑动仅 `1/20`、T7 旋转 `0/3`。根因两项：① `touch-grid.html` 高频 `pointermove` 使用 `fetch(..., { keepalive: true })` 触发 Chromium 并发配额限制；② `com.heytap.browser` 在 HTML5 全屏态锁定竖屏导致 `user_rotation=1` 不生效。修正：移除 `keepalive`、在前端聚合 `pointermove` 至 `pointerup` 上报，改用常规浏览态（动态校准页内有效区） |
| 第 2 轮全量 | 常规浏览态（`364×619`） | **失败/崩溃（`66 s`，`SIGBUS`）** | T1–T4、T7 及 T8 竖屏（累计 `seq=312`）跑通后，T8 横屏校准点 1 因旋转动画尚未收敛超时，且在退出执行 `ScrcpySessionDriver.stop()` → `LatestFrameSlot.setOnFrameAvailable(nil)` 时触发 **Swift 6 栈溢出（`SIGBUS`）**。根因：`OSAllocatedUnfairLock<(@Sendable (FrameSnapshot) -> Void)?>` 直接泛型存储裸闭包，每次 `publish()` 触发 `withLock` 都会叠加一层重抽象 thunk，数千帧后释放时递归销毁爆栈。修正：在 [LatestFrameSlot.swift](../../Packages/FlynKit/Sources/Media/LatestFrameSlot.swift) 引入 `FrameAvailableHandlerBox` 值类型包装，并补充 `10,000` 帧离线回归单测；清理该次崩溃遗留的单条 `localabstract:scrcpy_70345476` 转发，旋转后增加 `600–700 ms` 动画稳定等待 |
| 第 3 轮全量 | 常规浏览态（修复 `LatestFrameSlot` 后） | **部分通过（`112.2 s`，3,743 帧 `0` 错 `0` 崩溃）** | T2 `20/20`、T3 `20/20`（`midRevokeBlocked=true`）、T4 `20/20`、T7 `3/3`（`midDragRejected=true`）、T8 竖屏 `75/75`（P95 `0.229%`）、T8 横屏 `75/75`（P95 `0.356%`）全部通过且退出零崩溃；仅 T5 返回 `2/10`、T6 Home `2/10`。根因两项：① Chromium 历史干预策略（History Manipulation Intervention）拒绝无用户手势的 `popstate` 内 `pushState`，前 2 次消耗初始哨兵后第 3 次退出了标签页；② Home 后重开标签页导致页面 `eventSeq` 从 `1` 重置，被 `since: lastSeq` 过滤。修正：在 `pointerup` 手势内合法重压哨兵并在 T6 每轮重置采集器且增验 `topResumedActivity` 离开浏览器 |
| **第 4 轮全量（最终复测）** | **常规浏览态完整 T0–T9** | **全部通过（`80.245 s`，3,303 帧 `0` 错）** | 见下表完整逐项数据 |

## 第 4 轮完整复测脱敏数据（T0–T9 全通过）

执行命令（仅在授权期串行独占执行，平时由 4 项环境变量与 `/api/status` 前台核验强制关闭）：

```sh
FLYN_LIVE_ANDROID_CONTROL_AUTHORIZED=1 \
FLYN_LIVE_ANDROID_TEST_PAGE_COLLECTOR=http://127.0.0.1:18765 \
FLYN_LIVE_ANDROID_TARGET_FINGERPRINT=dev-dd5870cf \
FLYN_LIVE_ANDROID_RUN_FULL_SUITE=1 \
FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
swift test --package-path Packages/FlynKit --filter liveControlledAndroidFullValidationSuite
```

| 测试项 | 计划 / 实际通过 | 关键实测指标（视频像素空间 `496×1080` / `1080×496`） | 判定 |
| --- | --- | --- | --- |
| T0 建连与首帧 | `1/1` | `connectMs = 423.6 ms`，`firstFrameMs = 190.9 ms`，H.264 `496 × 1080` | 通过 |
| T1 竖屏有效区校准 | `1/1` | `inner = 364 × 619`，`sx = 1.3652`，`sy = 1.3656`，`origin = (0.2, 137.8)`，`pointerType = "touch"` | 通过 |
| T2 单指点按（Tap） | `20/20` | 接触时长 `54.8–66.8 ms`（要求 `< 300 ms`），最大位移 `0.00 px` | 通过 |
| T3 单指长按（Long Press）+ 中途撤权 | `20/20` + `1/1` | 接触时长 `761.3–807.1 ms`（设定 `750 ms`，要求 `500–1400 ms`），最大位移 `0.00 px`；150 ms 处切 `setViewOnly(true)` 立即阻断 `UP` 与后续点击/Home/返回（`midRevokeBlocked = true`），且视频保持硬解不冻结 | 通过 |
| T4 四向滑动（Swipe） | `20/20` | 上/下/左/右各 5 次，每条最少 `12` 个移动样本（要求 `≥ 6`），持续 `385.2–414.8 ms`（要求 `100–900 ms`），方向与跨度全部达标 | 通过 |
| T5 返回键（Back） | `10/10` | `INJECT_KEYCODE(AKEYCODE_BACK=4)`，10/10 触发测试页 `popstate`，测后页面保持前台可见（`stayedVisible = true`） | 通过 |
| T6 Home 键（Home） | `10/10` | `INJECT_KEYCODE(AKEYCODE_HOME=3)`，10/10 捕获 `visibilitychange = hidden` 且 `topResumedActivity` 离开浏览器切至主屏，均可干净返回测试页 | 通过 |
| T7 流中旋转（In-Stream Rotation） | `3/3` 完整往返 | 竖屏 `496 × 1080` ↔ 横屏 `1080 × 496` 连续 3 轮（6 次方向切换），第 1 轮在拖动按下态触发旋转，`geometryID` 单调递增，旧方向 `updateGesture` / `endGesture` 全部拒绝（`midDragRejected = true`），横竖屏后续点击均命中，`decodeErrors = 0` | 通过 |
| T8 竖屏 5 × 5 × 3 精度（含 pillarbox 留白） | `75/75`，留白误发 `0/8` | 视口 `460 × 650`（左上原点）；总体 P50 `0.65 px`、**P95 `1.14 px`（短边 `0.229%` ≤ `1.0%`）**、Max `1.18 px`；内部 9 点（27 次）P95 `0.72 px`（`0.145%`）；**边缘 16 点（48 次）单列 P95 `1.18 px`（`0.238%`）、Max `1.18 px`** | 通过 |
| T8 横屏 5 × 5 × 3 精度（含 letterbox 留白与 AppKit 左下原点） | `75/75`，留白误发 `0/8` | 校准 `inner = 791 × 264`、`sx = 1.3646`、`sy = 1.3778`、`origin = (0.6, 136.6)`；视口 `650 × 500`（左下原点 `isTopLeftOrigin = false`）；总体 P50 `0.93 px`、**P95 `1.76 px`（短边 `0.356%` ≤ `1.0%`）**、Max `1.77 px`；内部 9 点（27 次）P95 `0.94 px`（`0.190%`）；**边缘 16 点（48 次）单列 P95 `1.77 px`（`0.357%`）、Max `1.77 px`** | 通过 |
| T9 退出清理与共享 ADB 零干扰 | `1/1` | `reverseRemoved = true`，累计硬解 `3,303` 帧、`0` 解码错；移除本轮测试页单条 `tcp:18765` 转发后 1.5 s 复查：`adb reverse --list` 为空、宿主机 `pgrep -fl scrcpy` 为空、设备侧 `scrcpy` 进程 `0` 且临时 jar 已自动删除、共享 `adb` PID 全程保持 `4564`、手机旋转设置已恢复为 `accelerometer_rotation=1 / user_rotation=0` | 通过 |

## 结论与限制

1. **Android USB 有控输入核心闭环跑通**：在 `PMW110`（Android 17）上，经 Flyn 原生核心层（`InputRouter` / `DeviceInputExecutor` / `ScrcpySessionDriver`）完整通过点按、750 ms 长按、四向滑动、返回、Home、流中旋转与横竖屏 5 × 5 × 3 坐标准确度验收（横竖屏 P95 分别为短边 `0.229%` 与 `0.356%`，远低于 `1.0%` 通过线，且 16 次留白/黑边越界点误发为 `0`）。
2. **捕获并修复真实高频崩溃缺陷**：在 60 FPS 连续取流实测中定位到 `LatestFrameSlot` 直接在 `OSAllocatedUnfairLock` 泛型中存裸闭包的重抽象 thunk 栈溢出问题，已修复并纳入 10,000 帧离线回归单测。
3. **能力评级仍保持「部分」及待验证边界**：
   - 本轮为客户端核心层无头集成，**尚未验证**原生 AppKit 独立无边框窗口 + Metal `MTLDrawable.presentedTime` 上屏首帧与回显延迟；
   - **尚未验证**拔线/子进程异常退出重连恢复、20 次正式建连样本、Android 无线调试与 UHID 键盘/中文输入、以及双台 Android 隔离与另一版本 `adb` 并行冲突；
   - 因此[技术验证进度表](README.md#android)中「USB 视频与控制」与「旋转、裁剪与点击精度」（iPhone 侧 5 × 5 仍待补测）均保持「部分」。
