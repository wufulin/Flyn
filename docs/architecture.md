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
| 设备会话 (`DeviceSession`) | 每台设备独立管理连接、能力、代次、单调授权序号（与撤权同锁原子分配）、真实呈现凭据（`PresentationReceipt`）、生产端 `expectedGeometryID` 一致性（拒绝在途旧方向帧）与 `snapshotLock` 单调保护（旧快照绝不覆盖更新的同步撤权或新绑定）。换机、重绑、旋转或重连时清空呈现凭据并递增代次 |
| 视频管线 (`Media`) | 协议适配器解析视频，VideoToolbox 按序解码，离线合成器（`SyntheticFrameGenerator`）默认以 `.realisticPhone` 复用同源壁纸与示例图呈现自然手机画面及真实点击回显，Metal 严格区分 `producedAt`、`submittedAt` 与源自 `MTLDrawable.presentedTime` 的 `presentedAt`（不可用时保持 `nil` 并由门禁拒绝，绝不伪造上屏时间），按 `(generation, binding, frameID)` 唯一帧去重并在冻结期零上报 |
| 输入路由与串行临界区 (`InputRouter` / `DeviceInputExecutor`) | 按下固定目标、绑定、代次、几何、操作者及授权序号；`AtomicInputPermitBox` 临界区锁严格串行化最终校验、同步写入与撤权，消除 TOCTOU；仅投屏在分发层阻断 |
| 外部进程监管 (`ProcessSupervisor`) | 统一管理未来真机阶段的子进程组、持久化账本与重启限流；离线演示模式不激活真实账本回收 |

独立浅色控制台与各独立无边框设备窗口共享同一份会话状态，各设备窗独立维护位置、等比缩放与开闭生命周期，同一时刻全应用仅允许一个明确的输入目标。窗口不直接启动外部进程。

## 两条接入路径

### Android

通过 [ADB](https://developer.android.com/tools/adb?hl=zh-cn) 枚举设备和授权状态。USB 初次连接需手机确认。无线调试优先使用系统配对与自动发现，手动连接使用无线调试主页上的端口。配对码只在配对期间使用。

为每台目标设备指定 ADB 序列号，启动固定版本的 [scrcpy-server](https://github.com/Genymobile/scrcpy)，分别管理视频与控制连接。版本升级时一并检查服务端参数、封包与输入协议。隧道限定在本机，退出仅清理本会话创建的转发和进程。输入权限不足时保留可用视频。

### iPhone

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

## 分阶段验收

首周并行开展本地回放、Android 取流和 iPhone 独立触控复测。第二周先评审 iPhone 共存与同机核对，再决定混合控制范围。

| 阶段 | 可观察的结果 |
| --- | --- |
| 本地回放 | 两种宽高比的画面可切换和缩放。测试覆盖四角、中心、留白、旋转、跨 Retina 显示器及旧会话输入丢弃 |
| Android 单机 | 在授权测试机上完成 USB 投屏、点击和断线恢复，再验证无线配对与权限不足 |
| iPhone 可行性 | 分别验证投屏、独立触控和两者共存。故意错配两台设备时不发送任何输入 |
| 混合多机 | 验证分页、切换、插拔与睡眠唤醒不会串控。记录机型、系统版本、路数、分辨率、帧率、延迟分布与资源占用 |

首次分发前评估 App Sandbox、本地网络权限、辅助进程签名与公证。未确定的权限不写入工程默认配置。
