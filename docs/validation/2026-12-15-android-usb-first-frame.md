# Android USB 只读首屏、协议回放与退出清理实测

**2026-12-15，在单台已授权 USB Android 真机（`PMW110`）上完成 `FlynKit/AndroidBridge` 离线协议回放单测补齐与 5 轮串行只读 USB 首屏取流、仅投屏阻断及退出清理实测。** 离线协议回归全部通过；真机 5/5 轮均在 H.264 码流上完成 VideoToolbox 硬件解码首帧（建连中位 `492.7 ms`、首帧解码中位 `195.9 ms`、解码错误 `0`），仅投屏模式在服务端参数（`control=false`）与客户端分发层（`.viewOnlyBlocked`）双重阻断输入，退出后共享 `adb server` 未重启、本会话 `adb reverse` 与宿主机子进程残留均为 `0`。本轮属于**客户端核心层无头集成验证**（未经过 AppKit 桌面实窗与 Metal 上屏），未向手机发送任何控制输入，不替代桌面呈现验收或 20 次正式验收口径。

[技术验证进度](README.md) · [开发方案 · Android 主线](../macos-development-plan.md#android-主线) · [ADR 0004](../decisions/0004-adb-server-strategy.md) · [ADR 0005](../decisions/0005-process-supervision.md)

## 环境与基线

- **日期与时间**：北京时间 `2026-12-15 19:26–19:29`（CST）。
- **代码基线**：`origin/main` 提交 `56f47b9`（分支 `validate/android-usb-first-frame`，含本轮在 [AndroidBridgeTests](../../Packages/FlynKit/Tests/AndroidBridgeTests/AndroidBridgeTests.swift) 补齐的离线协议回放与清理单测）。
- **主机与工具**：
  - Apple Silicon（`arm64`）、macOS `26.7.3`（`25G342`）、Xcode `27.2`（`27B52`）、Apple Swift `6.4.2`。
  - `adb`：`1.0.41` / Version `37.0.1-15733141`（Homebrew 安装，运行时共享 `adb` 守护进程 PID 全程保持 `4564`）。
  - `scrcpy`：`5.0.1`（与 [ScrcpyProtocol](../../Packages/FlynKit/Sources/AndroidBridge/ScrcpyProtocol.swift) 的 `supportedServerVersion = "5.0.1"` 一致），配套 `scrcpy-server` SHA-256 为 `764eb6f79811d5211fe9df341120882ba9994c7a61b897d7bf3fb662e53bc536`。
- **测试设备（脱敏）**：唯一 1 台 USB 已授权 Android 真机，型号 `PMW110`，Android `17`（API `37`），物理分辨率 `1272 × 2768`，屏幕密度 `560 dpi`，`adb devices -l` 状态为 `device`（未记录真实序列号、屏幕像素或录屏）。
- **验证层级界定**：
  - **离线单测**：`Packages/FlynKit` 纯逻辑与本地回环/VideoToolbox 离线回归（无真机）。
  - **客户端集成（无头）**：通过 `ScrcpySessionDriver` + `AdbDeviceDiscovery` + `ProcessSupervisor` + `VideoToolboxDecoder` + `InputRouter` 直连真机；**未**启动桌面 GUI 窗口、**未**采集 Metal 上屏时间戳、**未**达到[验收口径](../macos-development-plan.md#验收口径)的 20 次正式验收样本量。

## 离线协议回放与清理回归

在触碰真机前，先核查 [ScrcpyProtocol](../../Packages/FlynKit/Sources/AndroidBridge/ScrcpyProtocol.swift)、[AdbDeviceTracker](../../Packages/FlynKit/Sources/AndroidBridge/AdbDeviceTracker.swift)、[ScrcpySessionDriver](../../Packages/FlynKit/Sources/AndroidBridge/ScrcpySessionDriver.swift) 与 [AndroidBridgeTests](../../Packages/FlynKit/Tests/AndroidBridgeTests/AndroidBridgeTests.swift)，补齐以下离线回归覆盖缺口：

- `ScrcpyStreamDemuxer`：逐字节极端拆包、粘包、不规则短读分片与空块输入；H.264 与 HEVC（`h265`）流头；中途旋转/尺寸变更会话包（含 `clientResized=false/true`）；非法编解码器、缺失 5.0.1 初始会话头包、非法会话尺寸（`0` 或超 `16384`）、超大外部包拦截，以及 `deviceName` / `codecID` / `initialSessionPacket` / `packetHeader` / `framePayload` 全部 5 个阶段的意外断流 EOF。
- `AdbTrackDevicesDemuxer`：逐字节拆包与整包粘包一致性、`device`/`unauthorized`/`offline` 与无线标识区分、非法长度头、超限负载与意外 EOF 拦截。
- `ScrcpySessionDriver` 离线回环与清理策略：
  - 协议版本不匹配（`4.9.0` vs `5.0.1`）时提前拦截，执行 `0` 条 `adb` 命令、启动 `0` 个子进程；
  - 仅投屏模式启动参数包含 `control=false`、`audio=false`、`cleanup=true`，且首部前断流（仅发 20 字节残缺设备名后断开）时自动回收本会话创建的 `localabstract:scrcpy_<scid>` 转发规则，绝不执行 `--remove-all` 或 `kill-server`；
  - 服务端异常退出（模拟退出码 `137`）时递增会话代次、解绑控制传输并拒绝后续输入；
  - 完整离线闭环（VideoToolbox 解码首帧 → 同步触控 64 字节核验 → 切仅投屏后 `.viewOnlyBlocked` 零发送 → `stop()` 清理本会话 `reverse`）。

离线执行命令：

```sh
env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
  FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
  swift test --package-path Packages/FlynKit
```

- **结果**：全量 4 个测试目标全部通过（`MediaTests` 8 项、`DeviceCoreTests` 75 项、`AppleBridgeTests` 9 项含 1 项真机烟雾跳过、`AndroidBridgeTests` 11 项含 1 项真机烟雾跳过；离线执行 101/101 通过，0 失败）。

## 真机只读 USB 首屏与清理实测

### 方法与计划样本

- **串行独占命令**：每轮单独执行 `FLYN_LIVE_ANDROID_SMOKE=1 FLYN_LIVE_IPHONE_SMOKE=0 swift test --package-path Packages/FlynKit --filter liveReadOnlyAndroidScrcpySmoke`。
- **驱动配置**：`isViewOnly = true`、`videoCodec = .h264`、`maxSize = 1080`、`maxFPS = 60`、`videoBitRate = 8_000_000`、`audio = false`、`control = false`、`cleanup = true`。
- **单轮流程**：`AdbDeviceDiscovery` 探测环境并确认唯一授权真机 → 推送 `scrcpy-server` 至 `/data/local/tmp/flyn-scrcpy-server.jar` → 在 `127.0.0.1` 分配临时端口并建立单会话 `adb reverse localabstract:scrcpy_<scid>` → 启动服务端并等待流头与首帧硬件解码 → 持续取流约 2 秒 → 通过 `InputRouter` 发起 1 次点击验证必须返回 `.rejected(.viewOnlyBlocked)` → 调用 `driver.stop()` 清理。
- **计划与实际样本**：计划连续串行 5 轮，实际执行 5 轮，**5/5 通过，0 失败，0 中断**。每轮前后分别记录共享 `adb` 守护进程 PID、`adb reverse --list`、宿主机 `pgrep -fl scrcpy`，以及设备侧 `scrcpy` 进程与临时 jar 状态（不执行 `adb kill-server` 或 `adb reverse --remove-all`）。

### 逐轮脱敏数据

| 轮次（北京时间） | 建连耗时 (`connectMs`) | 首帧解码 (`firstFrameMs`) | 建连 + 首帧 | 流尺寸 / 解码尺寸 | 2 秒窗口解码帧数 | 解码错误 | 仅投屏阻断 | `reverseRemoved` | 共享 `adb` PID（前 → 后） | 退出后 `reverse` / 宿主机残留 | 总耗时 (`totalMs`) |
| --- | ---: | ---: | ---: | --- | ---: | ---: | --- | --- | --- | --- | ---: |
| 第 1 轮（19:27:11） | `1287.1 ms` | `196.4 ms` | `1483.5 ms` | `496×1080` / `496×1080` | `19` | `0` | 通过 (`.viewOnlyBlocked`) | `true` | `4564` → `4564` | `0` / `0` | `3667.6 ms` |
| 第 2 轮（19:28:25） | `492.7 ms` | `203.5 ms` | `696.2 ms` | `496×1080` / `496×1080` | `17` | `0` | 通过 (`.viewOnlyBlocked`) | `true` | `4564` → `4564` | `0` / `0` | `2868.1 ms` |
| 第 3 轮（19:28:31） | `477.8 ms` | `195.9 ms` | `673.7 ms` | `496×1080` / `496×1080` | `12` | `0` | 通过 (`.viewOnlyBlocked`) | `true` | `4564` → `4564` | `0` / `0` | `2823.0 ms` |
| 第 4 轮（19:28:36） | `499.7 ms` | `141.6 ms` | `641.3 ms` | `496×1080` / `496×1080` | `12` | `0` | 通过 (`.viewOnlyBlocked`) | `true` | `4564` → `4564` | `0` / `0` | `2837.8 ms` |
| 第 5 轮（19:28:41） | `463.8 ms` | `171.7 ms` | `635.5 ms` | `496×1080` / `496×1080` | `13` | `0` | 通过 (`.viewOnlyBlocked`) | `true` | `4564` → `4564` | `0` / `0` | `2967.0 ms` |

- **汇总统计（5 轮）**：
  - **建连耗时**（`push` + `reverse` + 启动 `scrcpy-server` + 收到 80 字节视频流头）：中位数 `492.7 ms`，范围 `463.8–1287.1 ms`（首轮冷启 `1287.1 ms`，第 2–5 轮稳定在 `463.8–499.7 ms`）。
  - **首帧解码耗时**（收到视频流头至 `VideoToolboxDecoder` 输出首帧到 `LatestFrameSlot`，25 ms 轮询步进）：中位数 `195.9 ms`，范围 `141.6–203.5 ms`。
  - **建连至首帧解码总计**：中位数 `673.7 ms`，最大 `1483.5 ms`。
  - **画面与解码**：5/5 轮 `streamSize` 与 `decodedSize` 完全一致为 `496 × 1080`（由物理屏 `1272 × 2768` 按 `max_size=1080` 等比缩放对齐），累计解码 `73` 帧、`0` 解码错误。静止桌面场景下 Android 编码器按画面变化按需出帧，2 秒内 12–19 帧属正常变帧率行为，不作为高运动帧率基线。
  - **仅投屏阻断**：5/5 轮 `controlConnected == false`，`InputRouter.sendTap` 均在分发层返回 `.rejected(.viewOnlyBlocked)`，0 次控制消息发出。
  - **清理与零干扰**：
    - 5/5 轮 `ProcessSupervisor.runningEntries()` 为空、`adb reverse --list` 为空、宿主机 `pgrep -fl scrcpy` 为空；共享 `adb` 守护进程 PID 全程保持 `4564` 未被重启。
    - **设备侧异步自清理观察**：`driver.stop()` 立即关闭本机视频套接字、终止宿主机 `adb shell` 子进程并移除 `adb reverse` 后，手机侧 `scrcpy-server` 在极短时间窗口（`< 1s`）内仍可见处于 `cleanup=true` 收尾阶段；约 `1s` 后复查，5/5 轮均已完全退出（0 设备侧进程）且自动删除 `/data/local/tmp/flyn-scrcpy-server.jar`。

## 结论

1. **离线协议与清理回归闭环达成**：`AndroidBridge` 已覆盖拆包、粘包、不规则短读、H.264/HEVC、全阶段断流 EOF、协议版本不匹配前置拦截、异常退出代次淘汰及单会话 `reverse` 清理，全部 101 项离线单测通过。
2. **单机只读 USB 首屏客户端无头集成跑通**：在 `PMW110`（Android 17 / API 37）与 `adb 37.0.1` + `scrcpy 5.0.1` 组合上，连续 5/5 轮完成 USB 探测、建连、H.264 硬件首帧解码、仅投屏阻断和无残留清理，未重启共享 `adb server`。
3. **能力评级仍保持「部分」**：由于仅覆盖单机只读无头取流（5 轮），尚未覆盖桌面实窗 Metal 呈现、有控输入、旋转、重连及 20 轮正式验收样本，[技术验证进度表](README.md#android) 中「USB 视频与控制」由「待测」更新为「部分」，其余 Android 能力保持「待测」。

## 限制与下一步

1. **尚未验证的能力边界**：
   - 桌面实窗与 Metal 上屏呈现耗时（当前首帧仅测至 `VideoToolboxDecoder` 输出 `LatestFrameSlot`）；
   - 有控模式（`control=true`）下的点按、长按、滑动、Home、返回、点击坐标精度（5 × 5 网格）与操作回显时延；
   - 流中横竖屏旋转（动态 `sessionSizeChanged` 实机回放）、拔线/子进程异常退出重连恢复与 30 分钟连续取流稳定性；
   - Android 11+ 无线调试（配对端口/连接端口与自动发现）、UHID 基础键盘与中文组合输入；
   - 双台 Android 隔离与另一版本 `adb` 并行冲突复测（[ADR 0004](../decisions/0004-adb-server-strategy.md)）。
2. **设备侧 `cleanup` 尾延迟提示**：快速连续重连同一设备时，手机端 `scrcpy-server` 的 `cleanup=true` 会在断连后数百毫秒内删除 `/data/local/tmp/flyn-scrcpy-server.jar`；后续若实现自动快速重连，需评估是否按会话区分临时文件名或等待旧进程收敛，避免竞态删除新推送的 jar。
3. **下一步建议**：
   - 如需扩展到**单台授权 Android 真机的有控点击/滑动与坐标精度验证**（将向手机注入输入），须先征得用户明确确认，并在无敏感数据的测试页上执行；
   - 并行推进原生桌面实窗 Metal 呈现验收与 20 次建连正式样本采样。
