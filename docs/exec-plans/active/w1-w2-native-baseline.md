# W1–W2 原生工程基线与路线评审

- **对应里程碑**：[开发方案 W1–W2](../../macos-development-plan.md#6-开发排期)（原生工程骨架、回放窗口、Android USB 首屏、iPhone 路线评审）
- **开始日期**：2026-12-15
- **当前基线**：
  - `main` 当前仍为离线原型与独立工具真机验证文档（[技术验证进度表](../../validation/README.md) 已完成 iPhone 15 单机有线/无线 P0、P4、S1–S7 与相机互斥等独立实测）。
  - 首批原生工程骨架与四窗离线演示已在 Open PR #14（分支 `codex/feat/native-dual-window-offline-demo-20261214173116`）中实现，包含 `Flyn.xcodeproj`、`project.yml`、`App/Flyn/`、`Packages/FlynKit/` 与 `.github/workflows/native.yml`。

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

## 中途决定（仅末尾追加）

- `2026-12-15`：启用 `docs/exec-plans/active/` 作为跨会话接力清单，活跃计划严格控制在 1–2 份；W1–W2 完成后整体移入 `completed/`。
- `2026-12-15`：新增根目录 [Makefile](../../../Makefile) 与 [scripts/check-docs.cjs](../../../scripts/check-docs.cjs)，`make check` 统一收口原型校验、全量本地文档链接检查、FlynKit 离线单测与原生无签名构建，并与 [prototype.yml](../../../.github/workflows/prototype.yml) / [native.yml](../../../.github/workflows/native.yml) 共用同一组 target；保留 `node scripts/check-prototype.cjs` 兼容入口。
- `2026-12-15`：完成任务 4 离线协议回放单测补齐与单台授权 USB Android 真机（`PMW110`，Android 17）5/5 轮只读首屏、仅投屏阻断与退出清理无头集成验证，脱敏证据落盘至 [2026-12-15-android-usb-first-frame.md](../../validation/2026-12-15-android-usb-first-frame.md)，「USB 视频与控制」状态更新为「部分」（有控触控、桌面实窗呈现、旋转重连、无线调试与双机冲突另测）。

## 发现的问题与风险（仅末尾追加）

- `2026-12-15`：PR #14 累计 67 个文件、约 2.7 万行改动，合入后后续迭代需严格按本计划拆成独立小 PR，避免单分支持续膨胀。
- `2026-12-15`：当前缺少第二台物理 iPhone，P1/P2 双机隔离实测暂无法完成，在获得第二台授权测试机前保持「待测」状态，不得以单机结果外推。
