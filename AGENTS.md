# Flyn 开发约定

## 开始前

- 先读 [README](README.md)、[架构说明](docs/architecture.md)和[术语表](docs/glossary.md)。区分原型行为、原生方案与已验证的真机能力。
- 文档和面向用户的默认文案使用中文，术语统一按[术语表](docs/glossary.md)执行。代码标识符、命令与平台 API 保留原名。
- **文档与代码或最新实测对不上时**，以代码、协议定义和最新脱敏实测为准，先指出差异并与人确认，不要默默照着旧文档改代码。
- 按任务范围修改。原生工程骨架与离线演示已建立（`App/Flyn/`、`Packages/FlynKit/`、`project.yml`、`Flyn.xcodeproj`），当前开发基线、无签名构建与离线测试命令见 [README](README.md)；正式发行的 Xcode 版本、最低 macOS、签名、权限与第三方依赖变更仍在「需要先问人」边界内，改动构建或检查入口时同步回写 README。

## 每件事写在哪

同一类事实只在一处维护完整口径，别处放链接、不重复抄写：

| 内容 | 唯一来源 | 另外要同步 |
| --- | --- | --- |
| 项目定位、原型与原生入口、运行与检查命令 | [README.md](README.md) | 无 |
| 长期架构边界、模块职责、会话与输入安全不变量 | [docs/architecture.md](docs/architecture.md) | 为关键不变量维护对应的离线回归测试 |
| 影响骨架、交付形态或安全边界的决定 | [docs/decisions/](docs/decisions/README.md) | 决策转为「已接受」后再写入架构说明和默认配置 |
| 阶段目标、排期、实验计划、验收口径与历次实测索引 | [docs/macos-development-plan.md](docs/macos-development-plan.md) | 无 |
| 正在推进的跨 PR 阶段任务、验收命令与中途记录 | [docs/exec-plans/active/](docs/exec-plans/README.md) | 阶段完成后移入 `completed/`；涉及架构或硬边界变化时回写架构说明或 ADR |
| 各项真机能力的当前状态、风险与最新证据 | [docs/validation/README.md](docs/validation/README.md) | 脱敏实测放同目录，并在开发方案的「验证进度」追加一行 |
| 易混概念与代码命名口径 | [docs/glossary.md](docs/glossary.md) | 无 |
| 离线验证技能与功能地图（Agent 开工与交付前必读） | [.agents/skills/verify-flyn/SKILL.md](.agents/skills/verify-flyn/SKILL.md) | 新增功能或验证路径时同步更新 [.agents/skills/verify-flyn/features/README.md](.agents/skills/verify-flyn/features/README.md) |
| 开发规矩与人工确认边界 | [AGENTS.md](AGENTS.md)（[CLAUDE.md](CLAUDE.md) 引用它） | 无 |

## 需要先问人

以下改动或操作涉及安全、许可、设备状态或不可逆配置，执行前先确认：

- 选定或变更 Xcode 版本、最低 macOS、签名团队、App Sandbox、本地网络权限或开源分发许可；
- 引入、升级或内嵌第三方二进制与外部工具（如 `adb`、`scrcpy-server`、`UxPlay`、`pymobiledevice3`），尤其是涉及 GPLv3 等许可边界时；
- 放宽输入安全边界（只读阻断、同机核对、锁屏停发、过期代次丢弃）或修改架构分层规则；
- 清除或改写已有真机配对记录、重启或卸载共享 `adb server`，以及启动会打开桌面窗口、抢占焦点或注入系统键鼠的自动化操作。

## 执行与协作

- **执行计划与及时归档**：跨多个 PR 的阶段工作在 [docs/exec-plans/active/](docs/exec-plans/README.md) 维护执行计划，作为跨会话接力的唯一施工单。同一时间活跃计划控制在 1–2 份，阶段完成后立即移入 `completed/`；单 PR 可完成的小改动不建计划。
- **小 PR 与任务隔离**：一任务一分支/worktree，每个 PR 保持边界单一、可一次审完，并附明确验收命令。不要把无关重构、视觉精修与底层协议改动堆进同一个超大 PR。
- **高风险独立上下文复核**：涉及输入路由、同机核对、只读阻断、锁屏停发、会话代次淘汰、进程与转发清理、第三方依赖许可或架构分层规则的改动，合并前另开全新上下文的 agent 做独立反例复核，再由人审。
- **真机与共享资源不并行**：worktree 只隔离代码文件，不隔离物理手机、共享 `adb server`、AirPlay 端口和系统配对状态。多会话并行仅限离线构建、回放与单元测试；真机实验与共享端口调试必须串行独占。

## 验证记录

- 每完成一项真机验证就更新[技术验证进度表](docs/validation/README.md)中对应能力的状态和风险，在[开发方案的验证进度](docs/macos-development-plan.md#验证进度)追加本轮结果，链接对应的脱敏记录。通过、失败和中断都要写明日期、基线、环境、方法、计划与实际样本、结论、限制和下一步。复测保留原结果。
- 同步修正受影响的架构说明和 ADR。区分独立工具、客户端集成与正式验收，未测项保持待验证。

## 原型

- 修改 [Source](docs/prototype/Source/) 中的源文件。布局与选择看 layout.js，翻页看 paging.js，设备配置看 onboarding.js，操作分发看 controls.js 和 events.js。
- 运行 `node docs/prototype/Source/build.cjs`，同时提交源文件和生成的 Flyn.html。保留单文件离线体验、叠翼图标和原有入口。
- 运行 `node scripts/check-prototype.cjs`。修改交互时扩展对应的 QA 场景，按 README 使用独立离屏程序检查。历史 JSON 与效果图只在有意更新证据时替换。
- 未经明确要求，不启动会打开桌面窗口、抢占焦点或注入系统键鼠的自动化测试。区分静态检查、离屏模拟与真机结果。

## 原生端

- 按设备隔离会话、画面和控制队列。主线程负责界面状态，设备发现、解码和阻塞 I/O 放到后台。切换目标、断线或重新配对后丢弃过期输入。
- 仅投屏必须在操作分发层阻断输入。支持截图、触控、键盘等能力分别判断。保持每台设备的比例与方向，拒绝画面外点击。
- 设备调试和输入仅使用明确授权的测试设备。禁止提交真实配对记录、密钥、序列号、个人录屏和签名证书。日志隐藏设备标识、剪贴板和输入内容。
- 为会话状态转换、坐标变换、重连和多机隔离优先添加不依赖真实手机的测试。修改接口、数据流、权限或主要交互时同步更新 [docs/architecture.md](docs/architecture.md)。
- 引入第三方二进制前记录来源、版本、校验和、许可及更新策略。保留依赖锁文件，避免把本机路径或开发者团队 ID 写成共享默认值。
