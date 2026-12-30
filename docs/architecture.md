# Flyn macOS 客户端架构草案

## 当前基线

[离线原型](prototype/Flyn.html) 使用 JavaScript、Canvas 和本地素材模拟设备，设备数量上限 32 只用于检验布局。原生端已建立 [App/Flyn](../App/Flyn/) 与 Swift 6 模块 [Packages/FlynKit](../Packages/FlynKit/)，默认以零副作用离线演示模式运行原生多窗口三路回放（**1 个独立浅色半透明控制台浮窗 + 每台设备 1 个独立顶层无边框原生 `NSWindow`**，窗口间露出真实 macOS 桌面；A/B 可控回放，C 常驻仅投屏），详见[原生离线演示说明](native-offline-demo.md)。真实桌面实窗视觉与 5 分钟连续稳定性验收、真机客户端集成、系统兼容范围与并发上限仍待验证。

详细设计与工作量估算见 [macOS App 技术开发方案与排期](macos-development-plan.md)。本文维护长期架构边界，阶段目标、验收阈值及路线选择在开发方案中维护。影响工程骨架、交付形态或安全边界的待定事项记录在[架构决策记录](decisions/README.md)中，决策接受后再更新本文。

## 原生模块边界

| 边界 | 职责 |
| --- | --- |
| SwiftUI 控制台与 AppKit 多窗口管理器 (`App/Flyn`) | `DesktopWindowManager` 经 `DesktopWindowLifecycleGate`（登记先行、`delegate` 后置、嵌套程序化隔离与单通道防重入同步）原生托管 1 个独立浅色半透明浮窗控制台（`FloatingConsoleWindow`，宽 `248–306 pt`、圆角 `23 pt`、内边距 `12 pt`）、按 `deviceID` 管理的每屏独立顶层无边框 `NSWindow`（`BorderlessDeviceWindow`，视频四角 0 遮挡，画外底部 `30 pt` 拖窗与短签区，拖边等比缩放仅更新窗口几何且绝不改写内容 `zoomScale`）与按需延迟创建的外部非激活 Option 浮窗（`PrecisionHUDWindow`，仅设 `[.transient, .ignoresCycle]` 消除集合行为互斥冲突，按实时实窗坐标避让，关闭时 0 透明占位）；真实 `event.window` 注册表区分已注册 `.floating` 控制台与外部系统模态（`NSApp.modalWindow`）；直接接入 `DesktopWindowLayoutEngine`、`OfflineWorkspaceEventCoordinator` 与不可变截图回调句柄（`ScreenshotSheetBindingCallbacks`）；画布初始化与重绑经 `SurfaceRebindTracker` 先同步失效旧凭据并注册新绑定后再启用 `MetalVideoRenderer` |
| 离线工作区控制器、桌面排布与共享事件协调器 (`DeviceCore`) | `DesktopWindowLifecycleGate` 隔离冷启与程序重排防重入；`DesktopWindowLayoutEngine` 与共享 `DesktopWindowLayoutSignature` 计算屏幕级平铺/聚焦/总览各独立 `NSWindow.frame`，合并 `manualDeviceFrames`（开关 Option/显名绝不回位，仅显式切模式、重按平铺或恢复全部时经 `explicitLayoutActionRevision` 清除重排）并按实时设备窗与控制台 `frame` 计算外部 Option HUD 避让位置；`OfflineWorkspaceController` 彻底分离窗口几何缩放与主动内容缩放，维护跨窗唯一全局输入目标、三层作用域 Epoch（全局/按窗/按设备）、发起窗 vs 展示窗统一列表撤权、单设备窗关闭/恢复不重置会话与计数、拖窗/缩放 0 控制写入、按窗按 `presentationID` 截图与弹层槽位（`WindowModalSlot`）、独立应用级模态态（`isApplicationModalPresented`）、首击连击抑制与 B 恢复待呈现冻结幂等；`OfflineWorkspaceEventCoordinator` 为入队事件绑定作用域令牌并同步抢占失效；`OfflineZeroSideEffectGateway` 硬隔离真机枚举、外部驱动与真实账本回收 |
| 设备注册表 (`DeviceRegistry`) | 使用稳定的内部设备 ID 关联发现记录。USB 与无线地址可变，禁止仅凭设备名称或列表位置合并 |
| 设备会话 (`DeviceSession`) | 每台设备由 `DevicePermitStateMachine` 单锁独占托管全部输入许可相关状态（会话代次、连接纪元、不可重绑定 `ControlConnection`、锁屏态 `ScreenLockState`、授权策略/状态 `InputAuthorizationState`、视频/旋转冻结/新帧门禁、能力矩阵、同机证明 `BindingProof`、画布与真实呈现凭据 `PresentationReceipt`、当前手势与一次性令牌池）；非安全编排与诊断状态（设备元数据、画质档位、重连退避、帧延迟统计）独立存于零字段重叠的 `SessionOrchestrationStore`，快照由 `SnapshotBroadcaster` 锁外单调推送。换机、重绑、旋转、只读切换或重连时清空呈现凭据、丢弃旧绑定证明并递增代次 |
| 视频管线 (`Media`) | 协议适配器解析视频，VideoToolbox 按序解码，离线合成器（`SyntheticFrameGenerator`）默认以 `.realisticPhone` 复用同源壁纸与示例图呈现自然手机画面及真实点击回显，`NativeVideoSurfaceView` 在主线程完成最终设备/代次绑定核对、按帧有效尺寸更新 `videoContentRect` 并支持无窗离屏 `MetalVideoRenderer.renderOffscreen` 像素读回；Metal 严格区分 `producedAt`、`submittedAt` 与源自 `MTLDrawable.presentedTime` 的 `presentedAt`（不可用时保持 `nil` 并由门禁拒绝，绝不伪造上屏时间），按 `(generation, binding, frameID)` 唯一帧去重并在冻结期零上报 |
| 输入路由与单一权威许可内核 (`InputRouter` / `DeviceInputExecutor` / `DevicePermitStateMachine`) | 操作产生瞬间钉死不可变 `InputContext`（设备、会话代次、连接纪元、授权序号、几何、操作者与绑定）；`DeviceInputExecutor` 严格按「Phase 1 签发一次性 `InputPermitToken` → Phase 2 Burn-Before-Verify 原子销毁、复检并在同锁内经 `CommitWriteCapability` 同步写入 `ControlConnection`」两阶段执行；写入返回三态 `ControlWriteOutcome`（`committed`/`notSent`/`deliveryUnknown`，后两者永久关连接并严禁重试）；仅投屏与锁屏/状态不明（默认 `.unknown`）在分发层阻断 |
| 外部进程监管 (`ProcessSupervisor`) | 统一管理未来真机阶段的子进程组、持久化账本与重启限流；离线演示模式不激活真实账本回收 |

独立浅色控制台与各独立无边框设备窗口共享同一份会话状态，各设备窗独立维护位置、等比缩放与开闭生命周期，同一时刻全应用仅允许一个明确的输入目标。窗口不直接启动外部进程。

### 模块分层与依赖方向约束

原生工程由 `Packages/FlynKit` 内的四个 Swift 6 库目标与顶层 macOS 应用 `App/Flyn` 组成，依赖方向严格自上而下无环（由 [Package.swift](../Packages/FlynKit/Package.swift) 与离线守卫测试 `DeviceCoreTests / ArchitectureBoundaryAndInvariantGuardTests` 共同校验）：

```mermaid
flowchart TD
    App["App/Flyn（SwiftUI / AppKit 组合层）"]
    Android["AndroidBridge"]
    Apple["AppleBridge"]
    Media["Media"]
    Core["DeviceCore（纯领域与安全核心）"]
    App --> Android
    App --> Apple
    App --> Media
    App --> Core
    Android --> Media
    Android --> Core
    Apple --> Media
    Apple --> Core
    Media --> Core
```

| 层级 | 允许依赖的内部模块 | 禁止依赖 / 硬边界 | 当前实测与说明 |
| --- | --- | --- | --- |
| `DeviceCore` | 无（仅限 `Foundation` / `CoreGraphics` / `os` / `Darwin`） | 禁止导入 `Media`、`AndroidBridge`、`AppleBridge`、`AppKit`、`SwiftUI` 及音视频/渲染框架 | 已由 `packageManifestEnforcesLayeredTargetDependencies` 与 `sourceImportsComplyWithModuleLayeringBoundaries` 离线校验；`DevicePermitStateMachine.swift`、`InputCriticalSection.swift` 与 `InputRouter.swift` 由 `hotPathFilesContainZeroAwaitSuspension` 校验零 `await` / 非 GCD `async` / `Task` 派生 |
| `Media` | `DeviceCore` | 禁止导入 `AndroidBridge`、`AppleBridge`、`AppKit`、`SwiftUI` | `LatestFrameSlot.swift`、`VideoToolboxDecoder.swift`、`MetalVideoRenderer.swift` 同步校验零 `await` 挂起与零 `Task` 派生（仅保留 GCD `.async` 非阻塞派发） |
| `AndroidBridge` | `DeviceCore`、`Media` | 禁止导入 `AppleBridge`、`AppKit`、`SwiftUI` | `AndroidUsbCastingCoordinator` 与 `AndroidUsbResourceTracker` 在离线/回放或实机入口统筹 USB 发现授权分流、会话代次推进、原生视频视图提交与按代次独占/共享资源归属释放（详见[离线复验记录](validation/2026-12-28-android-usb-native-offline.md)）；`ScrcpySessionDriver` 经内部不可重绑定 `ScrcpyControlConnection`（有界 `SO_SNDTIMEO` 发送、三态 `ControlWriteOutcome`、先 `detachControlConnection` 再关套接字、隐藏可写引用仅暴露只读 `isControlConnected`）接入权威许可内核，流中旋转统一走 `freezeVideoInputForGeometryTransition`；长驻 `scrcpy-server` 子进程经 `ProcessSupervisor` 监管，短生命周期探测/转发命令（`AdbDeviceDiscovery`、`ScrcpySessionDriver` 的 `adb` 单次调用）目前仍直接使用 `Foundation.Process`，后续统一收口前须显式留意 |
| `AppleBridge` | `DeviceCore`、`Media` | 禁止导入 `AndroidBridge`、`AppKit`、`SwiftUI` | `IPhoneMirroringSessionController` 与 `CoreDeviceDriver` 均接入规范 `DeviceSession` 与不可重绑定 `ControlConnection`（`CoreDeviceControlConnection` 隐藏可写传输仅暴露只读 `isControlConnected`，`IPhoneMirroringSessionController` 经带 `expectedSession`/`expectedConnectionEpoch` 护栏入口启控；注：Python 桥侧 `touch_cancel` 当前无坐标回退至 `(0.5, 0.5)` 抬起，真实语义待真机实测确认）；长驻 `flyn_iphone_bridge.py` 经 `ProcessSupervisor` 监管；短生命周期设备枚举（`CoreDeviceDiscovery` 的 `xcrun devicectl`）目前直接使用 `Foundation.Process` |
| `App/Flyn` | `DeviceCore`、`Media`、`AndroidBridge`、`AppleBridge`（顶层组合层） | 禁止直接启动外部子进程（`Process` / `NSTask` / `NSUserUnixTask` / `posix_spawn` / `popen` / `openApplication` 等），禁止被任何 `FlynKit` 模块反向依赖 | 零外部子进程调用已由 `sourceImportsComplyWithModuleLayeringBoundaries` 离线校验；[project.yml](../project.yml) 已链接四个库产物，`WorkspaceViewModel` 默认运行在零真机副作用离线模式并组合 `AndroidUsbCastingCoordinator` 离线 USB 投屏协调入口，并接入 `AppleBridge` 的 iPhone 投屏会话 |

## 两条接入路径

### Android

原生 USB 协调器将协议块内的完整快照按序整批入队，文本与直接注入共用同一入口。已知设备撤权、离线、缺席或直接断线时，同步以事件序号更新该设备的授权代次并取消在途启动，旧注册不得恢复授权。最新接收与已应用的快照序号相等后才能启动，自动启动候选只在本轮有效。手动启动与重连同样在资源分配前复检授权代次及发现进度。重复授权不改变投屏会话代次。

通过 [ADB](https://developer.android.com/tools/adb?hl=zh-cn) 枚举设备和授权状态。USB 初次连接需手机确认。无线调试优先使用系统配对与自动发现，手动连接使用无线调试主页上的端口。配对码只在配对期间使用。

为每台目标设备指定 ADB 序列号，启动固定版本的 [scrcpy-server](https://github.com/Genymobile/scrcpy)，分别管理视频与控制连接。版本升级时一并检查服务端参数、封包与输入协议。隧道限定在本机，退出仅清理本会话创建的转发和进程。输入权限不足时保留可用视频。

### iPhone

原生投屏的连接、恢复、清理和帧元数据提交在同一台设备的 `DeviceSession` 内串行执行。中断或停止先撤销输入许可，再清理媒体并在主线程同步遮挡旧代次显示层，直至清屏或有效新代次帧确认上屏后才按代次解除遮挡。换代时丢弃旧绑定证明，移除旧画布，在新首帧到达前遮挡画面。无帧时分发层直接拒绝指针操作。解码器与会话独立分配几何代次，只有画布、会话、帧号、生产时间及画面几何均相符的回执才可转换编号。

离线回归 [workspaceRendersFirstFrameAndClearsWhilePaused](../Packages/FlynKit/Tests/AppleBridgeTests/IPhoneMirroringClientIntegrationTests.swift) 通过测试目录的相对符号链接编译 App 的工作区视图模型与独立窗口管理器。测试调用 `attachIPhoneMirroringSession`，核对独立无边框设备窗口在横竖屏切换下的宽高比同步、Metal 离屏读回的首帧标记以及暂停或在途帧未上屏时停止/中断的清屏隔离。模拟回执仅验证转发和拒绝逻辑，真机和实窗呈现另验。

[AirPlay](https://support.apple.com/zh-cn/102661) 负责画面。原型中的独立接收端名称是多机交互设想。首轮实验用 UxPlay 的 RTP 输出接入公共视频管线。并行评估在同一 CoreDevice 会话中接收开发者视频并发送触控。实际接收实现、并发能力、网络权限与分发许可均待验证。

触控单独评估 CoreDevice HID。有线基线使用 USB 信任配对，在手机开启[开发者模式](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)并重启确认后，检查[开发者隧道、磁盘映像与服务](https://github.com/doronz88/pymobiledevice3/blob/v11.69.0/docs/guides/cli-recipes.md#L594-L604)，再开启投屏。

[首次探测](decisions/0001-distribution-and-privileges.md#单机验证记录)确认非 root 进程可以通过 macOS 系统隧道连接 Indigo HID。随后用独立工具完成了 [P0 单机触控](validation/2026-12-14-iphone-p0.md)，iPhone 15 上点按、滑动、长按、Home 各通过 20/20。横屏需要按设备方向变换归一化坐标。

[P4 单机视频](validation/2026-12-14-iphone-p4.md)在同一机型上独立验证了 DisplayService 经开发者隧道输出 RTP/HEVC，VideoToolbox 可以解码并读回动态标记。20 次连接有 1 次在打开服务时中断。横屏下仍收到竖向像素缓冲，展示和输入映射需共用当前方向与有效区域。

[有线共存实验](validation/2026-12-14-iphone-coexistence.md)在同一个 RSD 会话中分别打开 DisplayService 与 Indigo HID，用手机事件和解码后的变色帧核对触控。长测曾因画面标记失配主动停止，期间未观察到 RTP 序号跳变或解码错误。接收端应分别记录传输、解码和画面校验状态，画面无法核实时暂停输入。客户端集成、跨版本支持、多机并发与中文输入仍待验证。

[无线接入方案](macos-development-plan.md#iphone-无线投屏与控制)将视频来源与开发者连接方式分开。Wi-Fi 上可评估 AirPlay 画面配无线 Indigo HID，或由同一无线 CoreDevice 会话提供视频和触控。后一种组合已在[已配对单机的无线实验](validation/2026-12-14-iphone-wifi.md)中连续运行 30 分钟。100 次点击均读到回显，其中 1 次按下与抬起时间戳相同。AirPlay 与无线触控共存仍待验证。USB 与 Wi-Fi 切换时重新核对配对身份，递增会话代次并丢弃旧输入。AirPlay 仅投屏无需建立开发者连接。

[无线重连复测](validation/2026-12-14-iphone-wifi.md#无线重连复测)中，`devicectl` 列出 `tunnelState=disconnected` 时，独立探针仍能连续读取设备信息。设备列表用于发现候选。会话以实际服务请求判断连通性，分别记录系统控制通道恢复、服务可用和画面恢复。重新连接 HID 后仍须核对新画面才能开放输入。

[有线息屏与相机冲突实测](validation/2026-12-15-iphone-sleep-camera.md)补充了两项客户端边界：① 即使仅请求 DisplayService 纯视频流、不请求音频，也会与相机和麦克风发生双向硬互斥（传感器被占用时启流返回 `code 9022`，取流期间阻断相机预览与录音，停流后立即恢复）；客户端若采用路线 B 须提供暂停取流或退回 AirPlay 的方案。② 最低亮度不降低投屏画质，手动锁屏期间会话不断但降为保活帧且应立即阻断输入，解锁后可直接复用原流恢复，单次电源键 HID 仅点亮锁屏界面不绕过人工解锁；`PreventUserIdleSystemSleep` 在正常退出和 `SIGKILL` 强杀后均由设备侧随连接断开立即释放。双机隔离仍待第二台物理 iPhone 验证。

## 会话与输入安全

视频状态与输入能力独立维护。只有当前画面、设备身份、控制连接和操作能力全部匹配时才允许发送输入。iPhone 两条链路无法确认来自同一设备时保持仅投屏。原型中的手动勾选只演示确认步骤，真机需验证可靠的绑定方法。

1. 根据窗口实际视频矩形去除留白，将指针转换为归一化坐标，再结合旋转与设备尺寸映射到平台坐标。落在留白区的事件直接丢弃。
2. 手势开始时固定目标与会话代次。方向、连接或目标变化时结束原手势并清空旧队列，不向新设备重放。
3. 视频丢失时暂停输入。控制断线时仍可查看画面。恢复连接后重新核对身份与能力，不自动补发结果未知的操作。

### 核心不变量与守卫测试映射

> **测试框架口径说明**：[Packages/FlynKit/Tests](../Packages/FlynKit/Tests/) 当前全部离线测试采用 **Swift Testing**（`import Testing`、`@Suite` / `@Test`，通过 `swift test --package-path Packages/FlynKit` 运行），尚未引入独立 `XCTestCase` 或 `App/Flyn` UI 自动化测试目标。下表严格按当前代码与测试实况登记；未落地或未自动化的红线显式标出，不以离线测试替代桌面实窗或真机验收。

| 核心不变量 / 安全红线 | 当前落地与覆盖状态 | 守卫测试定位（`Target / Suite.func`） | 未自动化项与当前限制 |
| --- | --- | --- | --- |
| **只读阻断**（仅投屏在分发层阻断全部输入，保留画面与本地截图） | **已落地 · 离线已自动化** | `DeviceCoreTests / DeviceSessionAndIsolationTests.viewOnlyBlocksAllInputButAllowsCapture`<br>`DeviceCoreTests / DeviceSessionAndIsolationTests.tapAndDoubleClickPolicyMatchesADR0009`<br>`DeviceCoreTests / OfflineDualWindowRegressionTests.fullMuseMouseKeyboardAndReadOnlySequence`<br>`AppleBridgeTests / AppleBridgeTests.routeBUnifiedBindingAndViewOnlyCapabilities`<br>`AppleBridgeTests / CoreDeviceDriverTests.coreDeviceDriverEndToEndWithMockBridge`<br>`AppleBridgeTests / IPhoneMirroringClientIntegrationTests.ac06_unverifiedAndMissingControlChannelsEnforceViewOnlyAndBlockTouchAndKeyboardAcrossAllStages`<br>`AndroidBridgeTests / AndroidBridgeTests.scrcpySessionDriverEndToEndOffline` | 桌面实窗 `AppKit` 事件到 `OfflineWorkspaceEventCoordinator` 的真实窗体点击接线未自动化（属实窗待验收） |
| **同机核对 / 同机绑定**（[ADR 0002](decisions/0002-iphone-route.md) 路线 A′ 唯一性、过期与换源失效；路线 B 身份核对；禁止按同名合并） | **判定层已落地 · 离线已自动化；真机双机待测** | `AppleBridgeTests / AppleBridgeTests.swappingVideoSourcesOrAmbiguousFramesSendsZeroTouches`<br>`AppleBridgeTests / AppleBridgeTests.routeABindingExpiresAndInvalidatesOnConnectionChange`<br>`AppleBridgeTests / AppleBridgeTests.routeBUnifiedBindingAndViewOnlyCapabilities`<br>`DeviceCoreTests / DeviceSessionAndIsolationTests.registryNeverMergesSameNameWithoutIdentityAndMigratesDisplays` | **未自动化 / 待验证**：缺第二台物理 iPhone，双真机错配与换源联调未测；路线 A 真实 UxPlay AirPlay 接收端与感知指纹/挑战图案端到端核对尚未接入 |
| **锁屏停发**（手动锁屏/保活帧或锁屏状态不明立即阻断输入与清理取消，唤醒仅点亮不绕过解锁） | **核心与双桥接默认门禁已落地 · 离线已自动化；平台真机锁屏事件探测待接入** | `DeviceCoreTests / DevicePermitStateMachineVerificationTests.realKernelDifferentialFuzzingMatchesReferenceModelWithZeroViolations`<br>`DeviceCoreTests / DevicePermitStateMachineVerificationTests.realKernelTargetedSecurityCounterexamples`<br>`DeviceCoreTests / DevicePermitStateMachineVerificationTests.realDeviceSessionIntegrationWithCanonicalAPI`<br>`AndroidBridgeTests / AndroidControlledInputOfflineTests.androidDriverDefaultsToUnknownScreenLockFailClosed`<br>`AppleBridgeTests / CoreDeviceDriverTests.coreDeviceDriverDefaultUnknownLockStateAndWriteFailureFailClosed` | **显式缺口**：`DevicePermitStateMachine`、`ScrcpySessionDriver` 与 `CoreDeviceDriver` 均已默认 `.unknown` fail-closed 并在锁屏放弃活跃手势时关闭受污染连接，但 `AndroidBridge`、`AppleBridge` 与 `flyn_iphone_bridge.py` 尚未接入真实设备锁屏/保活帧事件探测及真机验收（见[独立工具息屏实测](validation/2026-12-15-iphone-sleep-camera.md)） |
| **会话代次淘汰、一次性令牌与同步临界区防 TOCTOU**（旧代次帧与输入全部丢弃，Burn-Before-Verify 一次性令牌携带会话代次与连接纪元，校验/写入/撤权同锁串行，快照锁外单调推送） | **已落地 · 离线已自动化（含随机交错差分、线性化与 TSan）** | `DeviceCoreTests / DevicePermitStateMachineVerificationTests.realKernelDifferentialFuzzingMatchesReferenceModelWithZeroViolations`<br>`DeviceCoreTests / DevicePermitStateMachineVerificationTests.realKernelTargetedSecurityCounterexamples`<br>`DeviceCoreTests / DevicePermitStateMachineVerificationTests.realKernelConcurrentMultiThreadRaceAndLinearizabilityUnderTSan`<br>`DeviceCoreTests / ReferencePermitModelTests.differentialFuzzingMatchesReferenceModelWithZeroViolations`<br>`DeviceCoreTests / DeviceSessionAndIsolationTests.rejectsStaleFramesAndStaleInputs`<br>`DeviceCoreTests / DeviceSessionAndIsolationTests.criticalSectionRejectsWhenGenerationChangesRightBeforeCheck`<br>`DeviceCoreTests / DeviceSessionAndIsolationTests.concurrentStressYieldsZeroStaleDispatches`<br>`DeviceCoreTests / OfflineDualWindowRegressionTests.flny005CriticalSectionBarrierInterleavingsTenRounds`<br>`DeviceCoreTests / OfflineDualWindowRegressionTests.bDisconnectAndRecoverTenRoundsPreservesAAndCumulativeCounts`<br>`DeviceCoreTests / FLYN007ReworkCounterexampleTests.p0_2_sharedCoordinatorOrderedDownUpAndNoResurrectionAcrossRevocation`<br>`DeviceCoreTests / FLYN007ReworkCounterexampleTests.p1_2_concurrentGrantVsRevokeAndBidirectionalTenRoundBarrier`<br>`DeviceCoreTests / FLYN007Round2CounterexampleTests.r2_traceProbe1_p0_r2_1_queuedPointersInvalidatedAcrossAllPreemptions`<br>`DeviceCoreTests / FLYN007Round2CounterexampleTests.r2_traceProbe3_p1_r2_3_inFlightOldOrientationFrameAfterRotationMustNotLockGeometryID`<br>`DeviceCoreTests / FLYN007Round2CounterexampleTests.r2_traceProbe4_p2_r2_4_snapshotMonotonicityAgainstConcurrentSyncRevoke`<br>`AndroidBridgeTests / AndroidControlledInputOfflineTests.scrcpyControlConnectionThreeStateOutcomeAndOneWayClose`<br>`AppleBridgeTests / CoreDeviceDriverTests.coreDeviceDriverDefaultUnknownLockStateAndWriteFailureFailClosed`<br>`AppleBridgeTests / AppleBridgeTests.bridgePipeCodecAndToolVerification`<br>`AndroidBridgeTests / AndroidBridgeTests.adbGlobalRestartInvalidatesAllAndroidSessionsOnly`<br>`AndroidBridgeTests / AndroidUsbNativeIntegrationOfflineTests.ac04_usbDisconnectReconnectDisplaysNewSessionAndDropsStaleFramesBeforeAndAfterNewFirstFrame`<br>`AppleBridgeTests / IPhoneMirroringClientIntegrationTests.ac03_interruptionClearsDisplayedFrameAndBlocksInFlightAndLateFramesFromSessionA`<br>`AppleBridgeTests / IPhoneMirroringClientIntegrationTests.ac04_recoveryCreatesNewGenerationBRejectsAllStaleAFramesAndDelayedAClearAndDisplaysB`<br>`AppleBridgeTests / IPhoneMirroringClientIntegrationTests.ac05_activeStopClearsDisplayDistinguishesStoppedStateAndBlocksQueuedFrames`<br>`AppleBridgeTests / IPhoneMirroringClientIntegrationTests.ac05_ac03_inFlightCommittedMetalDrawableCannotUpdateVisibleOutputAfterStopOrInterrupt` | 真机 USB/Wi-Fi 切换、高频物理插拔与断网重连下的端到端代次淘汰尚待客户端真机集成验收；`DeviceCore` 临时废弃垫片删除与静态防旁路守卫排期在 PR 3b |
| **画面外拒点与坐标/方向/Retina 映射**（留白/黑边拒点、四角边界钳位、旋转与未知方向拒发、AppKit 原点翻转与跨 Retina 逻辑点一致） | **已落地 · 离线已自动化** | `DeviceCoreTests / CoordinateMapperTests.matchesDocumentedExample`<br>`DeviceCoreTests / CoordinateMapperTests.cornersCenterAndMaxPixelClamping`<br>`DeviceCoreTests / CoordinateMapperTests.rejectsLetterboxAndPillarboxClicks`<br>`DeviceCoreTests / CoordinateMapperTests.rotationMappingAndUnknownOrientationRefusal`<br>`DeviceCoreTests / CoordinateMapperTests.appKitOriginFlipZoomPanAndRetinaInvariance`<br>`DeviceCoreTests / CoordinateMapperTests.restoresKnownActiveCrop`<br>`DeviceCoreTests / OfflineDualWindowRegressionTests.fiveByFiveGridCornersAndLetterboxPortraitAndLandscape`<br>`DeviceCoreTests / FLYN006Round6RegressionTests.aspectLockedResizeZeroDoubleScalingAndCombinedContentZoomAccuracy`<br>`MediaTests / FLY004NativeWindowOfflineRegressionTests.ac02_landscapeAndPortraitPreserveAspectRatioAcrossSixObservationPoints` | 真实跨 Retina（1x/2x）外接显示器实窗拖窗与点击命中精度的桌面验收未自动化 |
| **跨设备隔离、单输入目标与手势不串控**（切换目标在原设备安全结束手势、跨窗/跨设备故障与弹层零串扰、选只读 C 同步撤权原目标且不授输入权） | **离线多会话已自动化；双真机待测** | `DeviceCoreTests / DeviceSessionAndIsolationTests.targetSwitchEndsGestureOnOriginalDeviceWithoutLeakingToNewDevice`<br>`DeviceCoreTests / DeviceSessionAndIsolationTests.concurrentStressYieldsZeroStaleDispatches`<br>`DeviceCoreTests / OfflineDualWindowRegressionTests.hundredTapsPerControllableDeviceAndHundredCrossWindowSwitches`<br>`DeviceCoreTests / OfflineDualWindowRegressionTests.secondaryWindowCloseAndReopenTenRoundsPreservesABAndReadOnlyC`<br>`DeviceCoreTests / FLYN007Round2CounterexampleTests.r2_group1_pendingSecondaryActivationThenRightArrowMustNotArmBackgroundB`<br>`DeviceCoreTests / FLYN007Round2CounterexampleTests.r2_group2a_bDisconnectRecoverRotateMustNotInterruptArmedA`<br>`DeviceCoreTests / FLYN007Round2CounterexampleTests.r2_group4_windowScopeAndBRecoveryIdempotency`<br>`DeviceCoreTests / FLYN007Round3RegressionTests.r3_item1_mainConsoleClickSecondaryC_revokesSynchronouslyAndKeepsMainActive`<br>`DeviceCoreTests / FLYN007Round3RegressionTests.r3_item2_dualWindowScreenshots_forwardReverseDismiss_andMultiModalCoexistence`<br>`DeviceCoreTests / FLYN007Round3RegressionTests.r3_item3_applicationModalGlobalRevokeAndNoAutoReauth_vsWindowSheet`<br>`DeviceCoreTests / FLYN007Round4RegressionTests.r4_a2_selectCAndClearSelection_noDoubleEpochBumpAndNoSwallowedImmediateReselect`<br>`DeviceCoreTests / FLYN007Round4RegressionTests.r4_c1_secondaryNormalSheetPreservesActiveMainA_whileGlobalPreemptionsStillRevoke`<br>`DeviceCoreTests / IndependentBorderlessWindowsTests.multiWindowLifecycleAndSafetyInvariants`<br>`AndroidBridgeTests / AndroidBridgeTests.adbGlobalRestartInvalidatesAllAndroidSessionsOnly` | 双台物理设备并发隔离及 AppKit 真实多窗口焦点切换未自动化 |
| **视频/控制状态分离与重连新画面核对**（视频丢失暂停输入；控制断线保留画面与截图；重连核对新画面与绑定前禁控且不补发排队操作） | **已落地 · 离线已自动化** | `DeviceCoreTests / ArchitectureBoundaryAndInvariantGuardTests.videoInterruptionPausesInputWhileControlFaultPreservesVideoAndCapture`<br>`DeviceCoreTests / ArchitectureBoundaryAndInvariantGuardTests.reconnectRequiresFreshFrameAndDoesNotReplayQueuedOperations`<br>`DeviceCoreTests / DeviceSessionAndIsolationTests.reconnectBackoffAndImmediateManualFallback`<br>`AppleBridgeTests / IPhoneMirroringClientIntegrationTests.ac01_connectAwaitsFirstFrameAndRendersSessionAFirstFrameAccurately`<br>`AppleBridgeTests / IPhoneMirroringClientIntegrationTests.ac02_inSessionOrientationSwitchingPreservesMarkersAndRotatedAspectRatio`<br>`AppleBridgeTests / IPhoneMirroringClientIntegrationTests.ac02_desktopWindowManagerSynchronizesAttachedMirroringWindowAspectRatioAcrossOrientationSwitches`<br>`AppleBridgeTests / IPhoneMirroringClientIntegrationTests.ac06_unverifiedAndMissingControlChannelsEnforceViewOnlyAndBlockTouchAndKeyboardAcrossAllStages` | 路线 B 相机/麦克风互斥（`code 9022`）的客户端暂停/降级策略尚未在原生驱动中实现与自动化 |
| **真实呈现门禁**（拒绝 `presentedAt == nil` 与异窗/旧绑定/倒退回执，旋转或重绑后待新帧真实呈现才开放输入） | **已落地 · 离线已自动化；真实上屏回调待实窗验收** | `DeviceCoreTests / OfflineDualWindowRegressionTests.delayedBPresentationForeignReceiptsAndHoldAcrossFirstFrameTenRounds`<br>`DeviceCoreTests / OfflineDualWindowRegressionTests.rotationTenRoundsClearsPresentationAndRequiresFreshPresentedFrame`<br>`DeviceCoreTests / FLYN007ReworkCounterexampleTests.p0_3_sharedCoordinatorBindSurfaceSynchronouslyInvalidatesBeforeRendererRebind`<br>`DeviceCoreTests / FLYN007ReworkCounterexampleTests.p1_1_deduplicateSameFrameAndBRecoveryStaysFrozenUntilPresented`<br>`DeviceCoreTests / FLYN007ReworkCounterexampleTests.p1_1_threeTimestampsMissingPresentedAtRejectedAndFrozenZeroInflation`<br>`DeviceCoreTests / FLYN007Round2CounterexampleTests.r2_group2b_rapidABACoalescedSameSlotRebindMustRebindAndRejectStaleReceipt`<br>`MediaTests / MediaPipelineTests.frameSlotSeparatesGenerationAndPresentationMetrics`<br>`MediaTests / MediaPipelineTests.metalRendererThreeTimestampsDeduplicationAndFrozenSuppression`<br>`MediaTests / FLY004NativeWindowOfflineRegressionTests.ac03_switchFromDeviceAToDeviceBClearsAAndIgnoresLateAFramesBeforeAndAfterBFirstFrame`<br>`MediaTests / FLY004NativeWindowOfflineRegressionTests.ac04_currentDeviceDisconnectClearlyDisplaysDisconnectedIdentityInWindow`<br>`MediaTests / FLY004NativeWindowOfflineRegressionTests.ac05_closeAndReopenSameDeviceWindowShowsNoStaleFrameBeforeFreshFrameAndDisplaysNewFrameAfterArrival`<br>`MediaTests / FLY004NativeWindowOfflineRegressionTests.ac05_crossGenerationCloseAndReopenRejectsStaleGenerationExplicitSlotSnapshotThenDisplaysNewGenerationFirstFrame` | 真实显示器 `MTLDrawable.addPresentedHandler` 上屏时序、延迟分布与[四项实窗观察用例](validation/2026-12-28-native-window-offline-regression.md#3-必须在桌面观察的实窗验收用例ac-06--全部待执行)属桌面实窗待验收项 |
| **人工接管与单项能力独立判定**（人工接管先撤旧持有者再开放；触控/截图/Home/键盘/文本独立放行） | **已落地 · 离线已自动化** | `DeviceCoreTests / DeviceSessionAndIsolationTests.humanTakeoverRevokesPreviousOwnerBeforeGrantingNewOwner`<br>`DeviceCoreTests / ArchitectureBoundaryAndInvariantGuardTests.perCapabilityGatingBlocksUnavailableActionsIndependently` | 真实 iPhone/Android 键盘与中文组合输入能力探测尚未在真机验收 |
| **进程/转发清理、日志脱敏与离线零副作用隔离**（孤儿进程与 PID 复用保护、重启限流、单会话 `reverse` 清理、按代次独占资源释放与共享资源保留、日志脱敏、离线模式零真机/账本副作用） | **已落地 · 离线已自动化** | `DeviceCoreTests / ProcessSupervisorTests.crashRecoveryProtectsReusedPIDAndCleansMatchingOrphan`<br>`DeviceCoreTests / ProcessSupervisorTests.handlesCorruptLedgerGracefully`<br>`DeviceCoreTests / ProcessSupervisorTests.enforcesPerDeviceRestartRateLimit`<br>`DeviceCoreTests / ProcessSupervisorTests.redactsSensitiveIdentifiersPairingCodesAndTextPayloads`<br>`DeviceCoreTests / OfflineDualWindowRegressionTests.offlineBoundaryGuaranteesZeroRealSideEffects`<br>`DeviceCoreTests / OfflineDualWindowRegressionTests.timelineLogsGesturesAndGenerationsWithoutPrivateData`<br>`AndroidBridgeTests / AndroidBridgeTests.scrcpySessionDriverEndToEndOffline`<br>`AndroidBridgeTests / AndroidUsbNativeIntegrationOfflineTests.ac01_usbDiscoveryDistinguishesAuthorizationAndBlocksUnauthorizedWithoutTransientLaunch`<br>`AndroidBridgeTests / AndroidUsbNativeIntegrationOfflineTests.ac05_stopCastingReleasesOnlyOwnedSessionResourcesAndPreservesSharedAndOtherSessionResources`<br>`AppleBridgeTests / CoreDeviceDriverTests.coreDeviceDriverEndToEndWithMockBridge` | 真机强杀（`SIGKILL`）后的 `adb reverse` 与 `DisplayService` 会话回收仅在离线模拟或独立工具侧验证，客户端真机集成仍待实测（两条 `FLYN_LIVE_*_SMOKE` 入口默认跳过） |
| **模块分层边界与热路径零 `await`**（`Package.swift` DAG、源码级 `import` 方向、`App/Flyn` 零直接起进程、[ADR 0006（提议）](decisions/0006-concurrency-model.md) 热路径零 `await` 与零 `Task` 派生） | **已落地 · 离线已自动化** | `DeviceCoreTests / ArchitectureBoundaryAndInvariantGuardTests.boundaryParserDetectsHiddenImportsAndIgnoresComments`<br>`DeviceCoreTests / ArchitectureBoundaryAndInvariantGuardTests.packageManifestEnforcesLayeredTargetDependencies`<br>`DeviceCoreTests / ArchitectureBoundaryAndInvariantGuardTests.sourceImportsComplyWithModuleLayeringBoundaries`<br>`DeviceCoreTests / ArchitectureBoundaryAndInvariantGuardTests.hotPathFilesContainZeroAwaitSuspension` | 基于源码词法剥离与 `Package.swift` 平衡栈解析校验，未接入 SwiftSyntax AST 级或 Xcode 工程 `pbxproj` 自动校验；`project.yml` 的产物链接变更仍需人工复核 |

## 分阶段验收

首周并行开展本地回放、Android 取流和 iPhone 独立触控复测。第二周先评审 iPhone 共存与同机核对，再决定混合控制范围。

| 阶段 | 可观察的结果 |
| --- | --- |
| 本地回放 | 两种宽高比的画面可切换和缩放。测试覆盖四角、中心、留白、旋转、跨 Retina 显示器及旧会话输入丢弃 |
| Android 单机 | 在授权测试机上完成 USB 投屏、点击和断线恢复，再验证无线配对与权限不足 |
| iPhone 可行性 | 分别验证投屏、独立触控和两者共存。故意错配两台设备时不发送任何输入 |
| 混合多机 | 验证分页、切换、插拔与睡眠唤醒不会串控。记录机型、系统版本、路数、分辨率、帧率、延迟分布与资源占用 |

首次分发前评估 App Sandbox、本地网络权限、辅助进程签名与公证。未确定的权限不写入工程默认配置。
