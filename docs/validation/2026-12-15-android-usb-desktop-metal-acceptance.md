# Android USB 桌面实窗 Metal 上屏时序、20 次只读建连样本（组件级实窗）与边界核查实测

**2026-12-15，在独立工作树 `t3/android-usb-desktop-validation` 上，针对「Android USB 首屏与清理真机验证」（`validate/android-usb-first-frame` 工作树 5/5 无头只读实测）的下一步建议，完成按会话隔离远端临时 jar 改造、`MetalVideoRenderer` 零时间戳占位释放修复、原生桌面实窗 Metal 上屏时序验证、单台授权 Android 真机（`PMW110`）20 次零间隔只读建连实测，以及 Android 11+ 无线调试与双机/ADB 冲突（ADR 0004）边界核查。**

- **已实测通过**：
  - 离线视频管线 → 真实 macOS `NSWindow` + `MTKView` + `MetalVideoRenderer` 上屏时序（15/15 帧 H.264/NV12 真实 `MTLDrawable.presentedTime`，`missingDisplayTs=0`，唯一帧去重与冻结期零上报均通过）；
  - 真机 `PMW110` 20 次零间隔只读 USB 建连至桌面实窗 Metal 上屏（**第 1 轮**中途因宿主机 Mac 屏幕于 `20:02:47` 自动熄屏导致 7/20 通过、6–18 轮门禁正确拒绝 `presentedTime==0` 并在 `20:04:16` 亮屏后即刻恢复，原结果完整保留；**第 2 轮**亮屏状态下 **20/20 通过**，建连至实窗上屏 P50 `517.8 ms` / P95 `604.1 ms` / Max `666.9 ms` ≤ 5s，传输就绪至实窗上屏 P50 `106.3 ms` / P95 `126.4 ms`，`decodeErrors=0`、`missingDisplayTs=0`、`20/20` 仅投屏阻断、`20/20` 独立临时 jar 与单会话 `reverse` 零残留清理，共享 `adb` PID 全程保持 `4564`）。
- **已离线验证**：按会话隔离远端 jar（`flyn-scrcpy-server-<scidHex>.jar`）快速连续重连、启动中途 `reverse` 失败回滚清理、非法远端路径前置拦截、ADR 0004 双 Android 并行隔离与共享 `adb server` 全局重启（不干扰 iOS）、Android 11+ 无线 mDNS 配对/连接端口分离解析。
- **因条件/设备不足受阻（未假称通过）**：完整 `Flyn.app` 四窗目视与 5 分钟稳定性、有控输入（`control=true`）与 100 次操作回显、Android 无线调试真机实测（手机未开启无线调试广播且禁止擅自操作手机或改网络设置）、双机拔线与跨版本 `adb` 真机冲突实测（仅 1 台物理 Android、本机检出的 `adb` 均为同版本 `37.0.1` 且禁止未经确认重启共享 `adb server`）。

[技术验证进度](README.md) · [开发方案 · 验收口径](../macos-development-plan.md#验收口径) · [ADR 0004](../decisions/0004-adb-server-strategy.md) · [ADR 0005](../decisions/0005-process-supervision.md)

## 环境与基线

- **日期与时间**：北京时间 `2026-12-15 19:38–20:06`（CST）。
- **代码基线**：分支 `t3/android-usb-desktop-validation`（基于 `56f47b9`，未改动并行工作树 `validate/android-usb-first-frame` 中的既有 5 轮无头实测记录与未提交改动）。
- **宿主机与工具**：
  - Apple Silicon（`arm64`）、Apple M5 Pro（16 核 GPU，Metal 4）、内建 Liquid Retina XDR 显示器（`3024 × 1964 Retina`，可见逻辑工作区 `1512 × 894 pt`）。
  - macOS `26.7.3`（Darwin `25.6.0`）、Xcode `27.2`、Swift 6 严格并发模式。
  - `adb`：`1.0.41` / Version `37.0.1-15733141`（`/opt/homebrew/bin/adb`；共享守护进程 PID 全程为 `4564`；`adb mdns check` 返回 `adb discovery 0.0.0`，`adb mdns services` 为空）。
  - `scrcpy`：`5.0.1`（`/opt/homebrew/share/scrcpy/scrcpy-server`，与 `ScrcpyProtocol.supportedServerVersion = "5.0.1"` 一致）。
- **测试设备（脱敏）**：唯一 1 台 USB 已授权 Android 真机，型号 `PMW110`，Android `17`（API `37`），物理分辨率 `1272 × 2768`，密度 `560 dpi`，`adb devices -l` 状态 `device`（未记录真实序列号、屏幕像素或录屏；全程 `isViewOnly = true` / `control = false`，**0 次真机触控或按键发送**）。
- **并行线程隔离核验**：实测前检查当前运行中的兄弟线程（离线协议回放与离线有控输入准备），确认均未触碰物理手机与 `adb`，实测期间 `adb reverse --list` 与宿主机/设备侧 `scrcpy` 进程均处于独占干净状态。

## 代码准备与关键问题修复

### 1. 快速连续重连与 `cleanup=true` 远端临时 jar 亚秒尾延迟隔离

- **根因**：此前 `ScrcpySessionDriver` 固定推送至 `/data/local/tmp/flyn-scrcpy-server.jar`；经核查 `scrcpy-server 5.0.1` 的 `CleanUp.unlinkSelf()` 读取环境变量 `CLASSPATH` 执行异步 unlink，快速连续重连时旧会话退出后的亚秒级清理可能竞态删除新会话刚推送的同名 jar，且启动中途（如 `adb reverse` 失败）未回滚清理已推送文件。
- **改动**（[ScrcpySessionDriver.swift](../../Packages/FlynKit/Sources/AndroidBridge/ScrcpySessionDriver.swift)）：
  - `ScrcpySessionConfiguration` 新增 `usePerSessionRemotePath: Bool = true`，提前生成每会话 31 位随机十六进制 `scidHex` 并经 `resolvedRemoteServerPath(forScidHex:)` 派生独立路径 `/data/local/tmp/flyn-scrcpy-server-<scidHex>.jar`；
  - 新增 `validateRemoteServerPath(_:)`，在执行任何 `adb` 命令前拒绝相对路径、`..` 目录穿越与 shell 元字符；
  - 将 `LoopbackScrcpyListener` 与 `adb reverse` 纳入 `push` 后的统一回滚 `do/catch`，`stop()` 在停止子进程与移除本会话 `reverse` 后对本会话专属路径执行单文件 `adb -s <serial> shell rm -f <sessionRemotePath>`（绝不使用通配符、`--remove-all` 或 `kill-server`）。

### 2. 桌面实窗首帧/熄屏期 `MTLDrawable.presentedTime == 0` 占位释放修复

- **实窗首次实测发现的缺陷**：在真实 macOS WindowServer 环境下，当窗口首次 CoreAnimation 事务尚未完成合成、窗口被完全遮挡或宿主机显示器熄屏时，`CAMetalDrawable.presentedTime` 返回 `0.0`。此前 `MetalVideoRenderer.draw(in:)` 在提交前即锁定 `lastSubmittedUniqueKey = (generation, binding, frameID)`，回调收到 `0.0` 时虽然 `LatestFrameSlot` 正确拒绝该无效回执，但去重键从未释放——导致静止画面（Android 变帧率编码器不再推送新帧）在窗口恢复可见后永久无法重试获取真实上屏时间。
- **修复**（[MetalVideoRenderer.swift](../../Packages/FlynKit/Sources/Media/MetalVideoRenderer.swift)）：新增 `releaseUnpresentedSubmissionClaim(snapshot:bindingKey:)`，当 `addPresentedHandler` 收到 `presentedAtNanoseconds == nil` 且当前仍为同一 `(generation, binding, frameID)` 时释放去重占位；有效 `presentedTime > 0` 仍保持严格唯一帧去重，冻结期仍保持零上报，绝不伪造上屏时间。

## 离线验证结果

执行命令（通过 [Makefile](../../Makefile) 的 `make test-flynkit` 统一收口，显式关闭全部 env 门控真机与桌面窗口入口）：

```sh
make test-flynkit
```

新增并全绿通过的离线回归覆盖：
1. **按会话远端 jar 隔离、回滚与路径校验**（`perSessionRemoteJarIsolationRollbackAndValidation`）：非法路径（相对路径、`..`、分号、空格、目录末尾 `/`）前置拦截且 `0` 条 `adb` 执行；`push` 后 `adb reverse` 失败自动单文件 `rm -f` 回滚；快速连续 2 次会话使用不同 `scid` 与不同 `remoteServerPath`，`CLASSPATH` 与清理路径一一对应。
2. **ADR 0004 双 Android 并行隔离与全局重启**（`adr0004DualAndroidIsolationAndGlobalRestartOffline`）：两台模拟 Android（独立 serial / 端口 / `scid` / 远端 jar）+ 1 台 iOS 并行运行；`AdbServerMonitor.handleGlobalServerRestart()` 仅递增两台 Android 代次、阻断两台旧代次控制输入（控制套接字 0 字节写入）、产出「正在恢复 2 台设备」聚合横幅，iOS 会话代次与控制态不受影响；停止设备 1 仅移除设备 1 的 `reverse` 与远端 jar，绝不执行 `--remove-all` 或 `kill-server`。
3. **Android 11+ 无线 mDNS 解析**（`androidWirelessMdnsServiceParsing`）：`AdbTrackDevicesDemuxer.parseMdnsServices` 严格区分 `_adb-tls-pairing._tcp` 与 `_adb-tls-connect._tcp`，支持 IPv4 与 `[IPv6]:port`，自动过滤传统非 TLS `5555` 端点。
4. **Metal `presentedTime == 0` 占位释放与去重**（`metalRendererThreeTimestampsDeduplicationAndFrozenSuppression`）：验证 `releaseUnpresentedSubmissionClaim` 仅释放未获真实显示时间的提交占位，不破坏三时间戳门禁与冻结期零上报。

## 桌面实窗 Metal 上屏时序实测（组件级，无真机）

- **执行命令**：`FLYN_LIVE_DESKTOP_METAL_VALIDATION=1 FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 FLYN_LIVE_ANDROID_FORMAL_ACCEPTANCE=0 swift test --package-path Packages/FlynKit --filter desktopRealWindowMetalPresentationTiming`
- **方法**：在主线程创建非激活、忽略鼠键事件、不抢占焦点的原生无边框 `NSWindow`（`248 × 540 pt`，`.floating` + `[.canJoinAllSpaces, .transient]`）与 `MTKView`（`bgra8Unorm`、`60 fps`），绑定生产 `MetalVideoRenderer` + `LatestFrameSlot`，输入 15 帧真实 `VideoToolboxDecoder` 解码的 `496 × 1080` NV12 帧，随后额外重绘 200 ms 验证唯一帧去重，并切入 `isFrozenForDisconnect = true` 重绘 150 ms 验证冻结期零上报。
- **实测结果（Apple M5 Pro / Metal 4）**：
  - 解码送显 `15/15` 帧，总绘制 `drawCount = 20`，回执 `15`，有效 `MTLDrawable.presentedTime` 上屏 `15/15`（`missingDisplayTs = 0`、`rejected = 0`、`duplicate = 0`）；
  - `decode → submit`：P50 `1.19 ms`，P95 `20.99 ms`；
  - `submit → display scanout`（真实 `MTLDrawable.presentedTime`）：P50 `21.35 ms`，P95 `24.40 ms`；
  - `decode → display scanout`：P50 `22.62 ms`，P95 `42.21 ms`；
  - 冻结期增量 `frozenDelta = 0`。

## 真机只读 20 次正式建连与桌面实窗 Metal 上屏实测

### 方法与计划样本

- **执行命令**：`FLYN_LIVE_ANDROID_FORMAL_ACCEPTANCE=1 FLYN_LIVE_ANDROID_ROUNDS=20 FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 FLYN_LIVE_DESKTOP_METAL_VALIDATION=0 swift test --package-path Packages/FlynKit --filter liveAndroidUSB20RoundsDesktopMetalFormalAcceptance`
- **配置**：`isViewOnly = true`、`control = false`、`audio = false`、`cleanup = true`、`usePerSessionRemotePath = true`、`videoCodec = .h264`、`maxSize = 1080`、`maxFPS = 60`；20 轮零间隔连续执行，复用单桌面实窗并在每轮前通过 `MetalVideoRenderer.rebind` 切换绑定代次与帧槽。
- **计划与实际样本**：计划 20 轮连续采样；执行 2 次完整 20 轮测试（第 1 轮中途遇宿主机自动熄屏，保留原记录；第 2 轮亮屏复测 20/20 全通过）。

### 第 1 轮原始记录（2026-12-15 20:02:42–20:04:18 CST · 中途宿主机自动熄屏，7/20 通过）

- **时间线与根因证据（`pmset -g log`）**：
  - `20:02:42–20:02:47`：第 1–5 轮全部通过（`startToWindowMs` 为 `737.1`、`554.7`、`539.6`、`553.8`、`519.4 ms`，`missingDisplayTs = 0`、`decodeErrors = 0`、`reverseRemoved = true`、`jarCleaned = true`）。
  - `20:02:47 +0800`：宿主机 Mac 触发系统空闲熄屏（`Notification: Display is turned off`；此时 `caffeinate` 仅持有系统防休眠断言而非显示器防熄屏）。
  - `20:02:47–20:04:16`：第 6–18 轮均完成 USB 建连、VideoToolbox 硬件解码（`decErr = 0`）、仅投屏阻断（`viewOnly = true`）与资源零残留清理（`rev = true`、`jar = true`、`left = 0`），但因 Mac 显示器已物理关闭，WindowServer 返回 `MTLDrawable.presentedTime == 0.0`（每轮 6 秒内拦截 `285–340` 次无效回调），Flyn 呈现门禁**正确拒绝伪造上屏时间**，导致第 6–18 轮判定 `FAIL`。
  - `20:04:16 +0800`：显示器重新点亮（`Notification: Display is turned on`），第 19 轮在熄屏拦截 268 次后立即借 `releaseUnpresentedSubmissionClaim` 恢复真实上屏（`startToWindowMs = 5199.5 ms`），第 20 轮恢复常态（`startToWindowMs = 601.6 ms`、`missingDisplayTs = 0`）。
  - **退出即刻核查**：共享 `adb` PID 保持 `4564`，`HOST_SCRCPY=NONE`、`adb reverse --list` 为空、`REMOTE_JARS=NONE`、`REMOTE_SCRCPY=NONE`。

### 第 2 轮完整亮屏复测（2026-12-15 20:05:04–20:05:22 CST · 20/20 全部通过，总耗时 13.132 s）

| 轮次 | 建连 (`connectMs`) | 流头→解码 (`headerToDecodeMs`) | 解码→提交 (`decodeToSubmitMs`) | 提交→扫描 (`submitToPresentMs`) | 解码→上屏 (`decodeToPresentMs`) | 流头→实窗 (`headerToWindowMs`) | 起点→实窗 (`startToWindowMs`) | 解码帧 / 错 / 缺戳 | 仅投屏 / 清理 | 本轮独立 jar |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- | --- |
| 1 | `473.7` | `158.8` | `10.20` | `24.26` | `34.46` | `193.2` | `666.9` | `3 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-043674e1.jar` |
| 2 | `413.9` | `80.7` | `3.58` | `21.23` | `24.81` | `105.5` | `519.4` | `2 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-34c36a43.jar` |
| 3 | `355.6` | `86.6` | `15.80` | `24.05` | `39.85` | `126.4` | `482.1` | `3 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-269dc0d7.jar` |
| 4 | `361.1` | `82.3` | `2.48` | `20.93` | `23.41` | `105.8` | `466.9` | `2 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-7eafd48b.jar` |
| 5 | `497.8` | `78.6` | `6.67` | `20.99` | `27.66` | `106.3` | `604.1` | `2 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-2b98bd78.jar` |
| 6 | `407.9` | `96.5` | `5.25` | `18.12` | `23.37` | `119.9` | `527.7` | `3 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-31b3d712.jar` |
| 7 | `414.6` | `82.6` | `1.73` | `18.93` | `20.66` | `103.2` | `517.8` | `2 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-40f8b271.jar` |
| 8 | `399.5` | `79.9` | `4.45` | `20.34` | `24.79` | `104.7` | `504.2` | `2 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-7692908c.jar` |
| 9 | `444.9` | `94.0` | `8.08` | `24.18` | `32.26` | `126.2` | `571.2` | `2 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-204fe0fd.jar` |
| 10 | `398.5` | `71.2` | `14.33` | `23.91` | `38.24` | `109.4` | `507.9` | `2 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-5b16d2cb.jar` |
| 11 | `418.6` | `67.2` | `17.71` | `17.20` | `34.90` | `102.1` | `520.7` | `2 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-1cecf57a.jar` |
| 12 | `415.1` | `91.9` | `9.16` | `21.15` | `30.30` | `122.3` | `537.4` | `3 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-101e720e.jar` |
| 13 | `398.2` | `70.7` | `14.07` | `20.81` | `34.89` | `105.6` | `503.7` | `2 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-748fd064.jar` |
| 14 | `402.5` | `98.0` | `3.74` | `16.92` | `20.65` | `118.7` | `521.2` | `2 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-5920aadd.jar` |
| 15 | `381.3` | `75.0` | `10.95` | `20.30` | `31.25` | `106.3` | `487.6` | `2 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-656bb995.jar` |
| 16 | `423.7` | `82.9` | `17.44` | `21.09` | `38.53` | `121.4` | `545.1` | `2 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-0588f3a7.jar` |
| 17 | `372.2` | `72.5` | `11.28` | `20.25` | `31.52` | `104.0` | `476.2` | `2 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-235b72fd.jar` |
| 18 | `405.8` | `82.1` | `3.44` | `18.15` | `21.59` | `103.7` | `509.5` | `2 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-0739cd32.jar` |
| 19 | `409.9` | `73.8` | `10.18` | `23.87` | `34.04` | `107.8` | `517.8` | `2 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-51bb76f0.jar` |
| 20 | `408.1` | `71.3` | `14.33` | `21.53` | `35.86` | `107.2` | `515.3` | `2 / 0 / 0` | 阻断 / 净 | `flyn-scrcpy-server-0418ef5f.jar` |

- **第 2 轮汇总统计（20/20 通过，全量 `streamSize = 496 × 1080`）**：
  - **建连耗时（`connectMs`）**：P50 `407.9 ms`，P95 `473.7 ms`（范围 `355.6–497.8 ms`）；
  - **传输就绪 → 首帧解码（`headerToDecodeMs`）**：P50 `80.7 ms`，P95 `98.0 ms`；
  - **解码 → Metal 提交（`decodeToSubmitMs`）**：P50 `9.16 ms`，P95 `17.44 ms`；
  - **Metal 提交 → 真实屏幕扫描（`submitToPresentMs`）**：P50 `20.93 ms`，P95 `24.18 ms`；
  - **解码 → 真实上屏（`decodeToPresentMs`）**：P50 `31.25 ms`，P95 `38.53 ms`；
  - **传输就绪 → 实窗上屏（`headerToWindowMs`）**：P50 `106.3 ms`，P95 `126.4 ms`；
  - **完整端到端建连起点 → 实窗上屏（`startToWindowMs`）**：P50 `517.8 ms`，P95 `604.1 ms`，Max `666.9 ms`（满足首帧 P95 ≤ 5 秒口径，实测余量 > 8×）；
  - **快速连续重连与即时清理**：20 轮之间 0 人工延迟，使用 20 个互异临时 jar，未出现 `cleanup=true` 尾延迟误删新 jar；退出后即刻检查共享 `adb` PID 保持 `4564`、`adb reverse --list` 为空、`HOST_SCRCPY=NONE`、`REMOTE_JARS=NONE`、`REMOTE_SCRCPY=NONE`。

## 无线调试、双机与 ADR 0004 状态及阻塞边界核查

| 项目 | 当前核查结果 | 分类 | 具体原因与缺口 |
| --- | --- | --- | --- |
| **Android 11+ 无线调试** | 本机 `adb mdns check` 可用（`adb discovery 0.0.0`），`adb mdns services` 为空；已补齐离线 mDNS 配对/连接端口分离解析单测 | **真机受阻 / 离线通过** | `PMW110` 当前仅 USB 连接，未在手机端开启「无线调试」广播；禁止自动向真机发触控或擅自改动网络/安全设置，且不回退传统 `5555` 模式。需人工在手机开启无线调试并提供配对/连接信息后再实测配对、连接、换网恢复与 UHID 键盘 |
| **ADR 0004 状态核查** | [ADR 0004](../decisions/0004-adb-server-strategy.md) 当前状态为 **「提议」**（决策人待定），暂不改为「已接受」 | **待决策 / 缺实测** | 代码侧已落地：`AdbServerMonitor` 的候选路径查找顺序、最低版本判定、Android 会话登记/注销与 `handleGlobalServerRestart()` 全局代次递增+聚合横幅（不影响 iOS），并在本轮补齐双 Android 并行离线单测。代码侧**尚未落地**：实时 `track-devices` 长连接监听、自动检测共享 `adb server` PID 变化触发全局事件、以及 1/2/4s 退避自动重连驱动 |
| **双机隔离与跨版本 ADB 冲突** | 仅检测到 1 台物理 Android（`PMW110`）；本机检出的两份 `adb` 二进制（Homebrew 与本地历史工作目录）均为同一版本 `1.0.41 / 37.0.1-15733141` | **真机受阻 / 离线通过** | ① 缺少第 2 台物理 Android 设备，无法实测逐台拔线隔离与双机并发；② 缺少另一版本 `adb` 二进制，且 `AGENTS.md` 规定重启共享 `adb server` 须先人工确认；③ 方案 C（`ANDROID_ADB_SERVER_PORT` 私有端口）需 2 台设备并征得确认后单独实测，避免争抢当前 USB 设备或干扰共享 `adb` |
| **原生桌面完整多窗验收** | 组件级单窗 `NSWindow` + `MTKView` + `MetalVideoRenderer` 实窗上屏时序已实测通过 | **部分完成** | `Flyn.app` 当前默认处于 `.offlineDemo` 离线三路演示模式，尚未接入 `AndroidBridge` 实机流；4 窗真实桌面目视、跨显示器迁移、5 分钟连续稳定性与 VoiceOver 朗读仍待测 |
| **Android 有控输入与回显** | 本轮严格只读（`control=false`），未发送任何真机输入 | **未授权 / 另线推进** | 点按、长按、滑动、Home/返回、流中旋转、5 × 5 点击精度与 100 次操作回显需在用户明确授权并指定无敏感测试页后单独开展 |

## 结论与下一步

1. **首帧到桌面实窗的 20 次正式建连样本达成（只读 USB 路径）**：在亮屏桌面实窗条件下，20/20 轮零间隔完成建连、H.264 硬件解码、Metal 渲染、真实 `MTLDrawable.presentedTime` 上屏、仅投屏阻断和即刻零残留清理，端到端首帧 P95 为 `604.1 ms`（远优于 ≤ 5 秒口径）；按会话隔离临时 jar 有效消除了快速重连 `cleanup=true` 尾延迟竞态。
2. **明确保持谨慎评级**：[技术验证进度表](README.md) 中「USB 视频与控制」、「原生工程与回放」与「首帧与回显到窗口」均仅记为**「部分」**，「无线调试与基础键盘」与「双机与 ADB 版本冲突」保持**「待测」**，[ADR 0004](../decisions/0004-adb-server-strategy.md) 保持**「提议」**。
3. **下一步解锁条件**：
   - **解锁无线调试实测**：由用户在 `PMW110` 手动开启 Android 11+「无线调试」并确保与 Mac 同局域网，随后串行验证 mDNS 发现、配对端口/连接端口分离、无线首帧与换网恢复；
   - **解锁双机与 ADR 0004 冲突实测**：接入第 2 台授权 Android、准备一个不同版本的 `adb` 并获得用户明确允许重启共享 `adb server` / 启动私有端口 `adb` 实验，同时在 `AndroidBridge` 补齐 `track-devices` 长连接与 `server` 进程变化自动监听；
   - **解锁有控输入与 100 次回显**：待用户授权测试页后单独推进 `control=true` 操作精度与回显验收，再评估将 `AndroidBridge` 接入 `Flyn.app` 多窗口。
