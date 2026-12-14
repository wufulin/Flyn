# Flyn · 翎幕

一台 Mac 上的多手机工作台。用小型控制台管理 iPhone 和 Android，在无框画面之间切换、对照和定位。

![Flyn 平铺视图，四台手机和右侧控制台](docs/prototype/Previews/01-Tile.png)

**当前包含离线交互原型与原生 macOS 离线双窗口三路演示工程。** 离线原型用于单文件评审 32 台布局；原生工程位于 [App/Flyn](App/Flyn/) 与 [Packages/FlynKit](Packages/FlynKit/)，默认运行在严格隔离真机与外部驱动的离线演示模式（主窗 A/B 可控回放、副窗 C 常驻仅投屏）。桌面实窗验收、真机联调与签名分发尚未完成，详见[原生离线演示说明](docs/native-offline-demo.md)。

## 体验原型

克隆仓库后，在 Finder 中双击 [Flyn.html](docs/prototype/Flyn.html)。也可以单独复制这个 HTML 文件，无需安装依赖。GitHub 文件页用于查看源码。

- 点右上角「＋」体验 [iPhone 配置](docs/prototype/Previews/10-iPhone.png) 或 [Android 无线配对](docs/prototype/Previews/13-Wireless.png)。配对页点「填入示例」，请勿填写真实凭据。
- 在「＋」菜单选择 32 台，滚动或双指滑动翻页。双击一台手机放大，按 Esc 还原。鼠标移开时设备名称自动隐藏。
- 按 1、2、3 进入平铺、聚焦、总览。按住 Option 检查坐标。

[完整交互说明](docs/prototype/使用说明.md) · [翻页录像](docs/prototype/Previews/08-Swipe.mp4) · [品牌素材](docs/prototype/Brand/) · [架构说明](docs/architecture.md) · [原生离线演示说明](docs/native-offline-demo.md) · [技术验证进度](docs/validation/README.md) · [历次真机记录](docs/macos-development-plan.md#验证进度)

## 开发

### 原生 macOS 客户端（离线双窗口三路演示）

原生工程位于 [App/Flyn](App/Flyn/) 与本地 Swift Package [Packages/FlynKit](Packages/FlynKit/)，工程配置由 [project.yml](project.yml) 生成 [Flyn.xcodeproj](Flyn.xcodeproj)。当前基线为 Apple Silicon (`arm64`)、macOS 15.0（开发暂定）、Swift 6.0 严格并发模式，默认无 Team ID、不写入未定 entitlement、0 个内嵌第三方二进制。

在仓库根目录运行以下离线验证与无签名构建命令（不连接真机、不打开桌面窗口、不触碰真实会话账本；仅证明纯逻辑/无头回归，不替代真实桌面实窗验收或真机联调，分栏边界见[原生离线演示说明](docs/native-offline-demo.md#4-验证范围严格区分)）：

```sh
# 运行 FlynKit 全部 Swift 6 离线单元测试（显式禁用 env 门控真机烟雾入口）
env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
  FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
  swift test --package-path Packages/FlynKit

# 仅运行 FLYN-006 第四轮精准修复回归集（R4-A2 不重复推进代次、R4-B 不可变截图回调、R4-C1 普通 Sheet 按窗隔离）
env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
  FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
  swift test --package-path Packages/FlynKit --filter FLYN007Round4RegressionTests

# 仅运行 FLYN-006 第三轮精准修复回归集（列表撤权、按窗按 ID 截图弹层、应用级模态与主窗 M 图标）
env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
  FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
  swift test --package-path Packages/FlynKit --filter FLYN007Round3RegressionTests

# 仅运行 FLYN-007 第二轮反例验证集（作用域队列失效、跨路隔离、布局零交集、双向 C 迁移、旋转旧帧与快照单调性）
env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
  FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
  swift test --package-path Packages/FlynKit --filter FLYN007Round2CounterexampleTests

# 无签名编译 macOS 原生 App
xcodebuild -project Flyn.xcodeproj -scheme Flyn -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build

# 修改 project.yml 后重新生成 Flyn.xcodeproj（需安装 xcodegen）
xcodegen generate --spec project.yml
```

### 离线原型

原型工具只需 Node.js，CI 使用 Node.js 22。在仓库根目录运行以下命令。

```sh
# 修改 Source 后重新生成可分享的 HTML
node docs/prototype/Source/build.cjs

# 在临时目录复建，对比已提交的 HTML 并检查文档链接
node scripts/check-prototype.cjs
```

如已安装独立的 chrome-headless-shell，可用以下命令运行两种尺寸的离屏交互检查。检查不会改写已有的 QA 报告。

```sh
FLYN_HEADLESS_SHELL=/absolute/path/to/chrome-headless-shell node scripts/check-prototype.cjs
```

[Source](docs/prototype/Source/) 是原型的修改入口。[QA](docs/prototype/QA/) 保存检查脚本和原型阶段的历史记录。原生端建议先做可回放的单设备会话，逐步接入 Android 与 iPhone，具体边界见[开发约定](AGENTS.md)。

## 分发

尚未选定开源许可证。发布前需确认代码、品牌、壁纸和示例照片的授权范围，并核对拟随 App 分发的第三方组件及其许可。
