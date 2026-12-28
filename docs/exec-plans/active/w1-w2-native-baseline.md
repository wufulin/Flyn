# W1–W2 原生工程基线与路线评审

- **对应里程碑**：[开发方案 W1–W2](../../macos-development-plan.md#6-开发排期)（原生工程骨架、回放窗口、Android USB 首屏、iPhone 路线评审）
- **开始日期**：2026-12-15
- **当前基线（2026-12-22·FLY-003·`origin/main`）**：`6ced1534a36674b414250cfc50a34c708313c8ba`（`6ced153`，PR #24）；[project.yml](../../../project.yml)/[Info.plist](../../../App/Flyn/Resources/Info.plist)：`app.flyn.desktop` `1.0(1)`/`arm64`/macOS `15.0`暂定/Swift `6.0`严格并发、无Team ID/Hardened Runtime/Sandbox/本地网络权限、0内嵌二进制；[App/Flyn](../../../App/Flyn/)仅导`DeviceCore`+`Media`（`.offlineDemo`），未接双平台库；[FlynKit](../../../Packages/FlynKit/) `make check`全绿（20 Suite/142项：136通过+6门控跳过）。
- **历史起点（2026-12-15立项快照，已由`6ced153`取代）**：立项时`main`仅原型与独立工具文档（[验证进度](../../validation/README.md)），首批骨架在当时Open PR #14（已合入）。

## 阶段目标

1. 将原生工程基线合入 `main`，并把原型校验、本地文档链接检查和原生离线单测收口到统一命令。
2. 为关键安全与会话不变量建立「规则 ↔ 守卫测试」显式映射，守住模块边界。
3. 打通单台 Android USB 首屏（含协议回放单测），并补齐阻塞 iPhone W2 路线评审的关键真机实测，对路线 A / B 作出明确结论。

## 完成定义（每项 PR 适用）

- 一任务一分支/worktree，保持小 PR、单一主题，不夹带无关重构或视觉改动。
- 本机与 CI 检查全部通过（当前阶段至少 `node scripts/check-prototype.cjs`；PR #14 合入后同时通过原生构建与离线 `swift test`）。
- 涉及输入路由、同机核对、只读阻断、锁屏停发、会话代次淘汰、进程/转发清理或模块分层的改动，合并前完成一次全新上下文 agent 的独立反例复核。
- 离线单测与协议回放可并行开发；真机实验、USB/Wi-Fi 调试及共享 `adb server` / AirPlay 端口操作必须串行独占。
- 受影响的 [README.md](../../../README.md)、[AGENTS.md](../../../AGENTS.md)、[架构说明](../../architecture.md)、[技术验证进度表](../../validation/README.md) 或 ADR 在同一 PR 更新。

## 拆分任务（每项尽量独立成 PR）

1. [ ] **收口并合入原生工程基线（PR #14）**
   - 范围：完成 PR #14 的最终评审与合入；合入后更新 [README.md](../../../README.md) 的原生构建/测试命令，并修正 [AGENTS.md](../../../AGENTS.md) 中「原生工程尚未创建」的表述。
   - 验收：PR #14 的 `.github/workflows/native.yml` 与 `node scripts/check-prototype.cjs` 在 `main` 上全绿；不再往该大分支继续追加新功能。
2. [x] **统一本地与 CI 检查入口（`Makefile` / `make check`）**
   - 范围：依赖第 1 项。新增根目录 `Makefile`（或 `scripts/check.sh`），收口原型校验、本地文档链接检查和原生离线单元测试，本机提交前与 GitHub Actions 共用同一入口。
   - 验收：本机执行统一检查命令与 CI workflow 跑完全一致的步骤并全部通过。
3. [ ] **建立「核心不变量 ↔ 守卫测试」映射与分层校验**
   - 范围：依赖第 1 项。在 [架构说明](../../architecture.md) 中列出只读阻断、同机核对、锁屏停发、会话代次淘汰、画面外拒点、跨设备隔离等红线及其对应的 `XCTest` 名称；确认 `DeviceCore` / `Media` / `AndroidBridge` / `AppleBridge` / `App` 依赖方向符合分层约束。
   - 验收：每条已落地的红线都能定位到具体离线测试，未自动化项显式标出。
4. [x] **Android USB 首屏与协议回放闭环（离线先行、真机串行）**
   - 范围：依赖第 1 项。先在 `AndroidBridge` 补齐拆包、粘包、短读、断流与协议版本不匹配的离线回放单测；再在单台授权 Android 真机上串行验证 ADB 授权、scrcpy H.264 首屏和退出后转发/子进程清理（禁止全局重启共享 `adb server`）。
   - 验收：离线协议回归全绿；真机结果脱敏记录入 `docs/validation/` 并同步更新[技术验证进度表](../../validation/README.md)。
5. [ ] **iPhone W2 路线评审前置实测与定案**
   - 范围：真机串行项。按[技术验证进度表](../../validation/README.md)补齐阻塞路线决策的关键项：路线 A（UxPlay AirPlay 仅投屏与同机绑定）、路线 B 有线 30 分钟共存复测与 S4 无干预 30 分钟复测、相机冲突的客户端暂停策略评估；汇总输出 W2 路线评审结论并更新 [ADR 0002](../../decisions/0002-iphone-route.md)。
   - 验收：路线 A / B 的继续、降级或换路决定有完整脱敏实测支撑，术语口径与[术语表](../../glossary.md)一致。

## 五项验收缺口核对（FLY-003 · 基线 `6ced153` · 2026-12-22）

按[验收口径](../../macos-development-plan.md#验收口径)与[术语表](../../glossary.md#电源锁屏与验证口径)分四层：**原型**([Flyn.html](../../prototype/Flyn.html))≠**独立工具**(`pymobiledevice3`探针)≠**客户端集成**(离线无头/无头真机/组件单窗/完整`Flyn.app`，5项均未完成`Flyn.app`实机集成)≠**正式验收**(20次实窗首帧P95≤5s；≥100次实窗回显Android≤150ms/iPhone≤300ms，单机与四机各路均适用；横竖屏5×5×3 P95≤短边1%边缘单列、留白0；四机2h；每平台≥10次恢复0残；错机/只读/旧代次/未知重放均0；下称「实窗上屏」均指真`MTLDrawable.presentedTime`)。**通用脱敏记录**：归档`docs/validation/`，必填日期/基线SHA/系统工具版本/脱敏设备/路线传输/样本分位数/恢复上屏与退出清理分栏（0 UDID/配对/明文/画面），下仅列增补字段。源码与单测均位于`Packages/FlynKit/{Sources,Tests}/`。

**实窗回显计时（§3、§5 B1、四机各路及其单机对照）**：同一 Mac 单调时基，从获准操作开始写入控制通道到目标实窗首次呈现同机同代次、匹配唯一序号的结果帧（取该帧 `MTLDrawable.presentedTime`）。机端事件仅核命中。缺戳、错序或未回显均记失败，计入实发总数，整组不通过，不剔除或补样。

### 1. 桌面实窗 — **未达标（留 `189bd6b` 历史组件单窗，`6ced153` 待复验）**
- **基线与差异**：`6ced153`。历史[12-15 桌面实窗](../../validation/2026-12-15-android-usb-desktop-metal-acceptance.md)（`189bd6b`）；`189bd6b..6ced153`（经`1b67d0c`/PR #24）`MetalVideoRenderer`/`App/Flyn`/测试体`0`改，但`1b67d0c`改链路调用的`LatestFrameSlot.swift`（`+18` `FrameAvailableHandlerBox`）与`VideoToolboxDecoder.swift`（`+16` `adoptSessionKey`），故**不免重测**，待复验。
- **实现/记录**：`App/Flyn`（`.offlineDemo`）、`DeviceCore`（`DesktopWindow*`/`OfflineWorkspace*`/`CoordinateMapper`）、`Media`；单测`DeviceCoreTests`/`MediaTests`；门控`desktopRealWindowMetalPresentationTiming`（`FLYN_LIVE_DESKTOP_METAL_VALIDATION=1`）。历史仅**组件单窗**（15/15 NV12真戳，`decode→scanout` P95 `42.21ms`，冻结`0`，熄屏`0`戳拒收恢复）；`Flyn.app`四窗**0实测**。
- **缺口与复验**：缺组件单窗复验、`Flyn.app`四窗/5m稳定、失焦/系统模态撤权、VoiceOver、1x/2x双屏迁移拔屏（缺双屏按[方案 §6](../../macos-development-plan.md#开工清单与依赖)延期至W8前，不以单屏替）、真机接线（B6/B8，[ADR 0007](../../decisions/0007-quality-tiers.md)/[0009](../../decisions/0009-tap-and-double-click.md)提议）。*前提*：`make check`绿，获授权亮屏在场（禁未授权键鼠注入）。*操作判据*：①跑`FLYN_LIVE_DESKTOP_METAL_VALIDATION=1`（关余`FLYN_LIVE_*`）`desktopRealWindowMetalPresentationTiming`（15帧+200ms去重+150ms冻结）：15/15真戳（`missingDisplayTs/rejected/duplicate/frozenDelta=0`）；②启`Flyn.app`（`1512×894`/`1920×1080`）验四窗/桌面透出/C只读/30pt拖窗缩放/Option·显名/关重开跑5m：0重叠裁切跳动、位移`0pt`、C写`0`、关重开不重置代次计数、5m 0崩0内存续涨；③选A`+1`后失焦再回，分触单窗Sheet与`NSApp.modalWindow`，于失焦/模态期及未重选前点按与快捷键：失焦与系统模态即全局撤权不自动重授（增量`0`），单窗Sheet仅撤本窗，重选`+1`；④VoiceOver遍历A/B/C行/只读/状态槽/模式分段/每页菜单/底部6钮：无陷阱且朗读完整；⑤（双屏就绪）1x/2x移窗点四角/中心/留白并副屏拖动/选中态拔屏：误差`≤1px`、留白`0`、拔屏回主屏保序止手势不串控。

### 2. Android USB 画面 — **部分（历史实窗待复验，恢复时限阻塞 B10）**
- **基线与差异**：`6ced153`。①`af8f342..6ced153`（[12-15 USB首屏](../../validation/2026-12-15-android-usb-first-frame.md) 5/5无头）多轮改驱动；②`189bd6b..6ced153`（`12-15 桌面实窗` 20/20组件单窗首帧P50 `517.8`/P95 `604.1ms`）：测试体与`MetalVideoRenderer` `0`改，但`1b67d0c`改只读主路径`ScrcpySessionDriver.swift`（`+132/-33`：`SO_SNDTIMEO`/`geometrySyncLock`+FIFO `AsyncStream`/流头·尺寸·切只读·`stop()`）、`LatestFrameSlot`（`+18`）与`VideoToolboxDecoder`（`+16`），故**`af8f342`/`189bd6b`仅留历史、不免重测**；③`1b67d0c..6ced153`（[12-15 USB有控](../../validation/2026-12-15-android-usb-control.md) 3/3旋转、3,303帧0错）`Sources/` `0`改，仅无头辅证。
- **实现/首帧与30m**：`AndroidBridge`+`Media`（未接线），单测`AndroidBridgeTests`；B5/B8/B10（[ADR 0004](../../decisions/0004-adb-server-strategy.md)/[0005](../../decisions/0005-process-supervision.md)/0007提议）。*复验*：获只读实窗授权、亮屏独占`PMW110`（禁触共享`adb`）：①跑`FLYN_LIVE_ANDROID_FORMAL_ACCEPTANCE=1 FLYN_LIVE_ANDROID_ROUNDS=20`（`liveAndroidUSB20RoundsDesktopMetalFormalAcceptance`）：20/20首帧P95≤5s、0错0缺戳0残、共享`adb` PID不变；②接线与`track-devices`落地后`Flyn.app`实窗30m（0崩/断/错，0残）。
- **拔插（10轮）、强杀（10轮）与主动限流**：*故障注入授权（PID归属核验不代授权，缺授权或归属不明即阻塞）*：须由**测试设备与宿主机所有者（或项目负责人）**事前按类分别批准具体对象与故障动作——①拔插10轮：批准对指定脱敏目标Android（如`PMW110`）执行USB拔插；②强杀10轮：批准对本轮独占`scrcpy-server`子进程执行单次`SIGKILL`（禁触共享`adb`）；③**连续强杀单独授权（主动限流单列）**：另获批准在60s窗内对本轮独占`scrcpy-server`连续执行4次`SIGKILL`（不得以单次强杀授权替代，禁触共享`adb`）。*限流核对（两组及组间）*：每轮前核`ProcessSupervisor` 60s滑动窗（`maxRestartsPerMinute=3`），确认上轮重启移出窗且额度`3/3`（轮间及拔插→强杀组间等≥60s并记轮前额度），防限流误判失败。*拔插10轮*：凭拔插授权拔目标USB，验代次递增撤权后重插，起点`t_replug`=重插完成。*强杀10轮*：凭单次强杀授权并核账本PID/启动时间/归属后仅杀本轮独占子进程（`SIGKILL`），起点`t_exit`=进程退出。终点同为`t_present`=同机核对通过且新代次首帧实窗上屏。*主动限流单列（不计10轮率）*：凭连续强杀授权于60s内连杀本轮独占子进程4次，验第4次触`restartRateLimitExceeded`转手动明示、旧输入`0`，冷却≥60s手动恢复上屏且0残。
- **恢复预算与判据（B10）**：来源：[方案 §2.2](../../macos-development-plan.md#身份会话与输入契约)/`DeviceSession` `1/2/4s`退避（≤3次，3次转手动）；ADR 0005/`ProcessSupervisor`每分≤3次重启；`ScrcpySessionDriver.acceptTimeoutSeconds=10s`（**起止点仅覆盖本地回环socket开始等待接入至单次`accept`完成**，不含清理、建连、核对与上屏，不能据此判定整次重试超时）；验收口径首帧P95≤5s。**`1+2+4=7s`仅退避之和，不含检测/USB重枚举/清理/建连/核对与上屏耗时，严禁作恢复时限**；整轮沿用**B10分组端到端时限（拔插`T_replug_max`与强杀`T_kill_max`未定案，列B10；如需另限单次重试全程超时，须在B10单独定义并确认预算）**。定案后分栏：①**恢复上屏**：各10/10满轮前额度`3/3`/`retryCount≤3`/单次`accept`等待≤`10s`（若B10另定单次重试全程上限一并满足）/`(t_present-t_replug)≤T_replug_max`或`(t_present-t_exit)≤T_kill_max`/旧输入重放`0`（转手动/超时/仅报错判失败）；②**退出清理**：`reverse`/进程/jar残`0`、共享`adb` PID不变。增补：组别/轮次/轮前额度/分段耗时（检测·重枚举·清理·退避·accept与建连核对·上屏·总计）/重试次数/共享`adb` PID。

### 3. Android USB 输入 — **部分达标（无头 T0–T9 免重测，实窗待测）**
- **基线与差异**：`6ced153`。`12-15 USB有控`属`1b67d0c`；`1b67d0c..6ced153`仅PR #24（`d415a5c`→`6ced153`）改`AndroidControlledInputOfflineTests.swift` `+3/-1`行（修越界滑动竞态），`Sources/**`、[android-control-validation](../../../scripts/android-control-validation/)与`liveControlledAndroidFullValidationSuite` `0`改，环境（`PMW110` Android 17/`adb 37.0.1`/`scrcpy 5.0.1`）与判据未变。**仅无头核心层T0–T9与横竖屏5×5×3在`6ced153`免重测**（不替实窗；接线或改坐标后实窗重测）。
- **实现/记录/缺口**：`DeviceCore`（`InputRouter`/`InputCriticalSection`/`DeviceSession`/`CoordinateMapper`）+`AndroidBridge`，未接线，**锁屏停发**与UHID/中文未落地。无头T0–T9全通（点按/750ms长按/四向滑各20/20、返回/Home各10/10、旋转3/3、5×5×3 150/150：P95短边`0.229%`/`0.356%`，边缘Max `1.18`/`1.77px`，留白`0/16`，0残未重启`adb`）。缺实窗100回显/5×5×3/切只读/锁屏停发/旧代次跨重连/接线/P3（§5 B3）/双机（[有控方案](../../validation/android-usb-controlled-input-plan.md)授权页、[ADR 0008](../../decisions/0008-text-input.md)/0009提议、B7/B8）。
- **实窗复验（无头免重测引上文）**：*前提*：落地锁屏停发并独立反例复核、接通`Flyn.app`实窗、获授权于亮屏独占`PMW110`开唯一序号色块页。*分项与双端观测*：①**100回显**：点按100次，按共用实窗回显口径计时，机端核`PointerEvent`，100/100且P95≤`150ms`（另报按下总时延）；②**横竖屏5×5×3**：每向75点+8留白，总体P95≤短边1%、**横竖屏16边缘点P95/Max单列**、留白`0`；③**实窗切只读（≥5轮，分空闲态与拖动在途态）**：经控制台切仅投屏后立即试发点按/Home/返回。*在途手势终止单列核验*：拖动在途切只读时发端同步撤权并仅发送1条原有效尺寸`ACTION_CANCEL`取消报文收束手势（空闲态无在途手势则不发），机端核对在途手势正常终止（`pointercancel`）且无残留按下态；*撤权后阻断计量区间（`ACTION_CANCEL`发毕/撤权生效之后）*：残留`MOVE`/`UP`及后续新点按、Home、返回均返`.viewOnlyBlocked`且该区间控制socket写入严格为`0`字节，机端核对除上述手势终止外`0`新增点按/滑动/按键；④**锁屏停发（≥5轮）**：可控态按电源键锁屏即发点按/滑动/按键，发端核锁屏阻断（socket `0`字节），解锁回页核`0`新增；⑤**旧代次在途输入跨重连（≥5轮）**：沿用§2故障注入授权与限流前提，须由设备与宿主机所有者（或项目负责人）另行批准对目标Android执行USB拔插或对本轮独占`scrcpy-server`子进程执行单次`SIGKILL`（PID归属核验不代授权，缺授权或归属不明即阻塞，禁触共享`adb server`）。拖动或连点中途执行获准故障操作（递增`generation`），断连期再点并重连至新代次上屏，发端核旧代次与断连期输入全弃（socket `0`字节、不入重连队列），机端核重连前后序号零补发（零重放），仅新代次上屏重授后新点`+1`。退出0残、共享`adb` PID不变。

### 4. iPhone 画面 — **未达标**
- **基线/实现/记录**：`6ced153`（下列全独立工具单机，不免重测客户端）。路线B在`AppleBridge`（`CoreDevice*`/`BridgePipeProtocol`/`flyn_iphone_bridge.py`）；路线A（UxPlay `-vrtp`）、接线、重连与相机暂停未实现；`AppleBridgeTests`仅Mock；`liveReadOnlyIPhoneDriverSmoke`（`FLYN_LIVE_IPHONE_SMOKE=1`）**0实测**。独立工具：[12-14 P4](../../validation/2026-12-14-iphone-p4.md)（`dc68d3a`，19/20、30m 108,159帧）、[12-14 共存](../../validation/2026-12-14-iphone-coexistence.md)（`5c838f4`，20/20、26m27s断）、[12-14 无线](../../validation/2026-12-14-iphone-wifi.md)（`ba3ddf7`/`32104f1`，20/20、30m 60.04FPS、服务重连1/1）、[12-15 息屏相机](../../validation/2026-12-15-iphone-sleep-camera.md)（`5e2b6a3`，S1–S3/S6–S7通、S4部分、相机/麦`code 9022`硬互斥）；路线A与客户端**0记录**。
- **首帧与30m**：B2–B4（[ADR 0001](../../decisions/0001-distribution-and-privileges.md)/0002/[0003](../../decisions/0003-iphone-bridge-delivery.md)提议）/B8–B10。*前提*：获只读与工具确认，独占1台已信任开开发者模式iPhone及`uvx`+`pymobiledevice3==11.69.0`（测A先确`UxPlay 1.73.7`）。*判据*：先跑`liveReadOnlyIPhoneDriverSmoke`（`decodedFrames≥10`/`decodeErrors=0`/`.viewOnlyBlocked`/`activeMediaAfterStop=0`/0残），补A/B对照定案ADR 0001–0003，接线后20/20实窗首帧P95≤5s、30m无断。
- **异常恢复（分路线分故障单列，分栏恢复上屏与退出清理）**：*前提与故障注入授权*：ADR 0001–0003定案、接线重连落地、按故障类型冻结端到端恢复时限（B10：含`T_replug_max`/`T_kill_max`/`T_wifi_max`/`T_wake_max`及路线A重选后同机重绑上屏上限`T_reselect_rebind_max`）；除只读实窗授权外，须由**测试设备、宿主机及测试网络所有者（或项目负责人）**按类分别批准具体故障对象与动作（PID/归属核验不代授权，缺授权或归属不明即阻塞）：①USB拔插——批准对指定脱敏iPhone物理拔插；②独占进程强杀——批准对本轮独占`flyn_iphone_bridge.py`执行单次`SIGKILL`（并核账本PID/启动时间/归属）；③**连续强杀单独授权（主动限流单列）**——另获批准在60s窗内对本轮独占`flyn_iphone_bridge.py`连杀4次（不以单次强杀授权替代）；④无线断网/换网与睡眠唤醒——批准对指定测试iPhone及受控独立测试Wi-Fi/宿主机执行关开Wi-Fi、切网或睡眠唤醒；全程禁改配对、禁触生产网络及`remoted`/`remotepairingd`/`utun`。同§2轮前核60s限流窗移出且额度`3/3`。*按适用路线分列最低轮数与起止事件（各组独立统计、不混算、不得以有线凑数替无线）*：①**有线（路线B USB / 路线A USB HID，总≥10轮）**：USB拔插**≥5轮**（纯有线10轮；起点`t_replug`=物理重插完成）+独占`flyn_iphone_bridge.py`单次`SIGKILL`**≥5轮**（核账本PID/启动时间/归属后执行；起点`t_exit`=进程退出）；②**无线（路线B Wi-Fi / 路线A Wi-Fi HID，各组独立达标）**：受控Wi-Fi断网/换网**≥5轮**（起点`t_net_ready`=手机与Mac均重入目标IPv6 Wi-Fi并获地址，上限`T_wifi_max`）+宿主机睡眠唤醒**≥5轮**（起点`t_wake`=宿主机唤醒完成且网络/USB就绪，上限`T_wake_max`）；路线A若因iOS断开AirPlay须人工重选接收端，整轮按下方「AirPlay人工重选单列组」独立统计与计时，不与自动恢复组混算；③**主动限流单列（排除在自动恢复成功率之外）**：凭连续强杀授权另跑**1轮**60s内连杀本轮独占`flyn_iphone_bridge.py` 4次，验第4次必触`restartRateLimitExceeded`转手动明示（禁继续自动拉起）、限流态旧帧/输入`0`，冷却**≥60s**待滑动窗移出且额度恢复`3/3`后人工手动触发恢复、达成下文对应路线的恢复终点`t_present`且退出`0`残。*恢复终点`t_present`（按路线与会话模式拆分，仅列表/隧道不算）*：**路线B**为「RSD同会话身份核对通过+代次递增+新代次动态帧实窗上屏」；**路线A**中仅投屏会话无需HID绑定（代次递增+新代次动态帧实窗上屏），**有控会话**须「CoreDevice/RSD身份核对通过+代次递增+按获准的A′方案（ADR 0002定案后）重新核对当前AirPlay画面源与HID目标唯一同机绑定通过+新代次动态帧实窗上屏」（有控会话在跨通道同机重绑确认前保持仅投屏/输入阻断，输入发送保持`0`）。*恢复统计、计时与通过判据（①②按以下两类独立统计，各适用组均须100%达标）*：**（a）自动恢复组**（路线B全部适用组，及路线A无需人工重选AirPlay的场景——如仅桥接进程单次`SIGKILL`/USB HID拔插且AirPlay未断，或AirPlay自动续流）：整轮计入自动恢复成功率，自原始故障起点（`t_replug`/`t_exit`/`t_net_ready`/`t_wake`）起算，须满足轮前额度`3/3`、`retryCount≤3`（`1/2/4s`退避）、`(t_present-原始故障起点)≤B10对应分组上限`（`T_replug_max`/`T_kill_max`/`T_wifi_max`/`T_wake_max`）、他机`0`扰、旧帧/输入`0`残，转手动/超时/仅报错判失败；**（b）AirPlay人工重选单列组**（路线A因iOS断开AirPlay必须人工重选接收端的轮次）：整轮归入本单列组，**不计入自动恢复成功率分子/分母**，亦不因人工重选AirPlay判自动恢复失败，但RSD控制侧仍须按`retryCount≤3`（`1/2/4s`退避）自动恢复（RSD控制侧转手动或超限仍判失败）且重选与跨通道同机重绑完成前全程保持仅投屏/阻断输入（输入发送保持`0`）；单列记录人工重选耗时，以人工确认重选完成时刻`t_reselect`为起点，须满足`(t_present-t_reselect)≤B10对应路线A重选后同机重绑上屏上限`（`T_reselect_rebind_max`）、他机`0`扰、旧帧/输入`0`残，且本单列组100%达标。*退出清理（各组通用）*：桥接/`AF_UNIX`/账本/`activeSessions`均`0`，防休眠释放，`remoted`未扰。增补：路线/故障类型/统计分组（自动恢复组vs AirPlay人工重选单列组）/轮次/轮前额度/起止戳（含`t_reselect`及人工重选耗时，若适用）与分段耗时/重试次数。
- **S4 防自动锁屏**：按[方案 S1/S4](../../macos-development-plan.md#iphone-息屏与锁屏专项验证)同机同锁屏先跑S1（对照须30m内自动锁，否无效）。实验组仅增防休眠断言（300s/120s续期），记申请/续期/亮屏锁定/动态帧/事件，连续30m无触碰与HID（干预重计）；全程亮屏解锁、续期成功且画面更新，满30m另获有控授权并满§5门禁发1次新点，**现场核验匹配事件与结果帧，仅归档脱敏事件序号、同机同代次匹配结果、上屏时间戳（`MTLDrawable.presentedTime`）与判定，明确不落盘原始画面**才通（普通取流不可替）。
- **相机互斥暂停**：B9按两种顺序分别冻结触发/提示/恢复策略、最少轮数 N、停流或拒起流上限 T、暂停观察时长 P 和恢复期限 R，冻结前阻塞。实现后各跑≥N轮。①先投屏再开相机，从请求打开相机到停流并提示原因≤T。②先占相机再投屏，从请求投屏到拒起流并提示原因≤T。各自从提示起保持暂停满P，相机全程可用、无流、输入发送0。关相机起至同机核对通过、新代次动态帧实窗上屏且提示消失≤R，旧输入0重放。逐轮记顺序、各起止戳、相机可用性、暂停期发送数、新代次上屏及退出清理（同上）。冻结后各轮均达标且0残才通过。

### 5. iPhone 输入 — **待确认（阻塞接入）**
- **跨项目接口与批准双门禁（`6ced153`）**：全仓查`docs/{architecture,macos-development-plan}.md`、`docs/decisions/0001–0009`、`docs/validation/*`、`docs/exec-plans/*`、`App/Flyn/*`、`AppleBridge`（`BridgePipeProtocol`/`CoreDeviceDriver`/`DeviceBindingVerifier`/`flyn_iphone_bridge.py`）与`AppleBridgeTests`：**①跨项目接口定义缺失**（仅内部NDJSON封装`pymobiledevice3==11.69.0` `IndigoHIDService`，无跨项目API/IPC/XPC契约）；**②明确批准依据/上游回执缺失**（ADR 0001–0003/0008全提议）。任一缺证维持**待确认（阻塞接入）**，齐备获准前**禁止接入**。
- **实现/历史**：路线B见`AppleBridge`（Mock，0真机有控）；缺跨项目接口/路线A′绑定/**锁屏停发**/键盘中文/接线。独立工具（非客户端/非批准）：[ADR 0001 §单机](../../decisions/0001-distribution-and-privileges.md#单机验证记录)（`3bb4e5b`，HID 7/7）、[12-14 P0](../../validation/2026-12-14-iphone-p0.md)（`5301d81`，四动作20/20、横屏5×3 15/15）、`coexistence`（P95 `160.66ms`、26m27s断）、`wifi`（100/100 P95 `227.54ms`、各1次`0ms`）、`sleep-camera`（S2 0发、S5点亮不解锁、S6 `143.61ms`）；客户端与跨项目接口**0记录**。
- **分阶段复验**：
  - *A（解阻塞前禁接入）*：须同具可追溯跨项目接口定义与该版本对应批准依据，缺任一项阻塞；取消跨项目接入单记范围变更且不得入B。齐备后批ADR 0001–0003/0008→落地锁屏停发与单测并独立反例复核。
  - *B1（单机与P1）*：获该机实窗投屏与有控输入授权后测100次回显（按共用实窗计时口径，P95≤`300ms`另报按下总时延）、横竖屏5×5×3（P95≤短边1%、边缘单列、留白0）、30m共存与锁屏停发；获第2台iPhone补P1≥20次错配（换源/同名/重入/截图失败/同画面），锁屏/只读/旧代次/错配均`0`，0残。**单机有控断线恢复（缺任一授权即阻塞）**：须**同时具备**①该机逐机有控输入授权与②由**测试设备、宿主机及测试网络所有者（或项目负责人）**按类批准的故障注入授权，沿用§4对应的对象/PID归属核验（不代授权）、60s限流窗`3/3`前置核对与B10分组端到端预算（禁改配对或触`remoted`；若含60s连杀4次主动限流须按§4另获连续强杀授权并单列）。按适用故障分列不混算：有线USB拔插≥5轮、本轮独占`flyn_iphone_bridge.py`单次`SIGKILL`≥5轮（无线路线另测受控Wi-Fi断/换网≥5轮与宿主机睡眠唤醒≥5轮）。每轮在可控拖动/连点中途触发获准故障（递增`generation`），失联期及同机重绑确认前试发≥5次点按/Home（不计入100次回显）；统计分组、计时与通过判据严格沿用§4分路线规则（自动恢复组自原始故障起点在`retryCount≤3`（`1/2/4s`）与B10对应分组上限内100%达标；路线A若因iOS断开AirPlay须人工重选接收端则整轮归入§4「AirPlay人工重选单列组」，不计入自动恢复成功率，RSD控制侧仍须按`retryCount≤3`自动恢复，以`t_reselect`起算满足B10路线A重选后同机重绑上屏上限`T_reselect_rebind_max`且单列组100%达标）；须先达成§4各自路线的恢复放行终点`t_present`（路线B为RSD同会话身份核对通过+代次递增+新代次动态帧实窗上屏；路线A有控会话须CoreDevice/RSD身份核对通过+代次递增+按获准的A′方案（ADR 0002定案后）完成当前AirPlay画面源与HID目标跨通道唯一同机重绑通过+新代次动态帧实窗上屏，跨通道同机重绑确认前保持仅投屏/输入阻断、输入发送保持`0`），再经显式重授发1次新序号点击；核对**两端零补发证据**——发端记录在途手势立即终止清队列且旧代次、失联期及重绑前输入零写入（`0`条NDJSON发送、不入重连队列），机端事件日志核对重连前后序号零补发/零重放且仅新代次重授后新点击`+1`，退出`0`残。
  - *B2（P2 双机无线隔离）*：*前提与故障注入授权*：A/B1与单机无线通、2台授权配对iPhone（缺第2台阻塞）、独占受控IPv6测试Wi-Fi与双标记页（路线A另须UxPlay+A′）；除逐机投屏/输入授权外，须由**两台测试iPhone及测试Wi-Fi/宿主机所有者（或项目负责人）**按设备分别批准对指定脱敏iPhone（机A/机B）及该受控测试Wi-Fi执行关开Wi-Fi断网与换网故障注入（禁改配对、禁触生产网络与`remoted`；若含独占桥接进程单次或连续强杀须按§4另获对应授权；缺授权或归属不明即阻塞）。*操作样本*：按[实验 P2](../../macos-development-plan.md#实验计划)/[无线顺序](../../macos-development-plan.md#单机无线验证顺序)全程拔USB同网上屏，分组逐机记实际样本数。
    - **获准输入**：交错、并发、切目标，每机 N≥100 次，核对两机日志与实窗回显，N/N 均仅目标命中，错机0。
    - **阻断**：每机在只读、切仅投屏、失联、重连后持旧代次四种场景各试发≥5次，逐组核发端零发送、两机零响应、恢复重授后零补发，不计入N。
    - **隔离与清理**：①逐机关开Wi-Fi断网、换网恢复，期间操另台须0断。失联即停发清队列；计时分组与恢复放行严格沿用§4各自路线规则——须先达成对应路线的恢复终点`t_present`（路线B为RSD同会话身份核对通过+代次递增+新代次动态帧实窗上屏；路线A有控会话须CoreDevice/RSD身份核对通过+代次递增+按获准的A′方案（ADR 0002定案后）完成当前AirPlay画面源与HID目标跨通道唯一同机重绑通过+新代次动态帧实窗上屏，跨通道同机重绑确认前保持仅投屏/输入阻断、输入发送保持`0`；若路线A触发AirPlay人工重选则按§4单列组计时且RSD侧自动恢复、重绑前输入为`0`），再经显式重授开放输入，未知重放`0`。②退出清理：逐机桥接/套接字/`activeSessions`/防休眠残`0`。增补：Wi-Fi/每机命中错机/统计分组与断网恢复分段耗时（含路线A重选耗时，若适用）/他机零断。
  - *B3（P3 键盘中文，无获准方案）*：*待确认与入口*：ADR 0008提议，iPhone未定（路线B复用媒体流Universal HID，禁隐式起第二媒体会话；路线A暂不开放文本；Android UHID/剪贴板与`TextComposer`/`Capabilities.keyboard`·`text`未落地）。入口：A（iPhone）+批ADR 0002/0008→落地探测/组合/切目标清未确认组合与脱敏单测并独立反例复核→授权与无敏感文本框页。*操作样本*：按平台与方式（设备端vs Mac端）**各20组**，覆英文/拼音候选/删除/组合提交/切目标焦点/接管撤权/无能力只读阻断；剪贴板路另验手机剪贴板保存恢复且Mac零改写；iPhone另核媒体流冲突。*判据*：①功能隐私：20/20文本一致、重复/残余/无能力发送均`0`、剪贴板恢复100%、iPhone媒体会话不新增且不阻断触控、日志0明文；②退出清理：进程/转发/媒体会话残`0`。增补：方式/探测/残余·剪贴板·媒体会话与脱敏审计。

### 共用复验：四机连续 2 小时正式验收（待验证）

1. **前提**：§2–§5接线与输入门禁全满，获实窗及逐机投屏/输入授权，独占双屏Mac/USB/4机（2 Android经USB接ADB/scrcpy，2已信任开开发者模式iPhone经USB接获准路线B），先取各机同路径单机回显基线（缺任一阻塞）。
2. **操作**：同`Flyn.app`开四路不同动态标记页，四窗上屏连计2h；持续核标记与帧更新，轮选四机、跨屏移窗切目标，每路≥100次唯一序号点，对照四机事件与上屏回显（仅目标机响应），按路记分辨率/收解呈帧率/丢帧/回显及CPU/GPU/内存/温度/网吞吐。
3. **通过与清理**：四路全程更新，崩/断/串控/跨机干扰均`0`；各路与单机均按共用实窗回显口径计时，**单机对照及四机各路均须满足对应平台绝对上限（Android USB P95 ≤ 150ms、iPhone 获准路线 P95 ≤ 300ms），且四机各路同时满足 ≤ 同机同路径单机基线 P95 × 1.5（两项均须达标，四机不豁免绝对上限）**，内存续涨须定位放行；退出逐机核进程/转发/临时文件/防休眠残`0`，共享`adb`未扰；脱敏归档，单机30m与双机隔离不可替。

### 阻塞汇总与文档差异（待确认）

- **阻塞**：B1 iPhone输入接口与批准双缺；B2–B4 ADR 0001–0003（签名/Hardened Runtime/Sandbox/本地网络/Xcode与最低macOS/许可、路线、GPLv3/FairPlay）提议；B5–B6 ADR 0004–0009（ADB冲突、短进程`Foundation.Process`、[ADR 0006](../../decisions/0006-concurrency-model.md)并发、画质、文本、315ms双击）提议；B7 **锁屏停发**未落地；B8 缺第2台双平台机/异版本`adb`/1x·2x双屏及授权独占；B9 相机暂停策略与两种顺序各自的 N/T/P/R 未冻结（见§4）；B10 **Android拔插/强杀、iPhone异常断线端到端恢复时限及路线A重选后同机重绑上屏时限未定案**（退避之和非恢复时限）。
- **文档差异**：①任务1、3复选框仍立项态且任务3写`XCTest`实为Swift Testing；②[native-offline-demo.md](../../native-offline-demo.md) §4记99项缺组件实窗（`6ced153` 142项：136+6跳过）；③`android-usb-controlled-input-plan.md`页首已完测但§1.2待授权；④`project.yml`链双平台库但`App/Flyn`未导；⑤进度表iPhone「通过」全为独立工具。

## 中途决定（仅末尾追加）

- `2026-12-15`：启用 `docs/exec-plans/active/` 作为跨会话接力清单，活跃计划严格控制在 1–2 份；W1–W2 完成后整体移入 `completed/`。
- `2026-12-15`：新增根目录 [Makefile](../../../Makefile) 与 [scripts/check-docs.cjs](../../../scripts/check-docs.cjs)，`make check` 统一收口原型校验、全量本地文档链接检查、FlynKit 离线单测与原生无签名构建，并与 [prototype.yml](../../../.github/workflows/prototype.yml) / [native.yml](../../../.github/workflows/native.yml) 共用同一组 target；保留 `node scripts/check-prototype.cjs` 兼容入口。
- `2026-12-15`：完成任务 4 离线协议回放单测补齐与单台授权 USB Android 真机（`PMW110`，Android 17）5/5 轮只读首屏、仅投屏阻断与退出清理无头集成验证，脱敏证据落盘至 [2026-12-15-android-usb-first-frame.md](../../validation/2026-12-15-android-usb-first-frame.md)，「USB 视频与控制」状态更新为「部分」（有控触控、桌面实窗呈现、旋转重连、无线调试与双机冲突另测）。
- `2026-12-22`（FLY-003）：锁定`6ced153`唯一基线并核对五项缺口：§1–§2 `189bd6b`历史实窗待复验，仅§3无头T0–T9免重测；列B10并补全全部专项复验与iPhone输入双门禁阻塞。

## 发现的问题与风险（仅末尾追加）

- `2026-12-15`：PR #14 累计 67 个文件、约 2.7 万行改动，合入后后续迭代需严格按本计划拆成独立小 PR，避免单分支持续膨胀。
- `2026-12-15`：当前缺少第二台物理 iPhone，P1/P2 双机隔离实测暂无法完成，在获得第二台授权测试机前保持「待测」状态，不得以单机结果外推。
- `2026-12-22`（FLY-003）：缺B1/B9/B10、ADR 0001–0009全提议、锁屏停发未落地、`1b67d0c`使`189bd6b`实窗需复验、文档5处滞后，待确认。
