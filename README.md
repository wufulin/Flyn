# Flyn · 翎幕

一台 Mac 上的多手机工作台。用小型控制台管理 iPhone 和 Android，在无框画面之间切换、对照和定位。

![Flyn 平铺视图，四台手机和右侧控制台](docs/prototype/Previews/01-Tile.png)

**当前包含离线交互原型与原生 macOS 离线独立多窗口三路演示工程。** 离线原型用于单文件评审 32 台布局；原生工程位于 [App/Flyn](App/Flyn/) 与 [Packages/FlynKit](Packages/FlynKit/)，默认运行在严格隔离真机与外部驱动的离线演示模式（1 个独立浅色半透明控制台浮窗 + 每台设备 1 个独立顶层无边框原生 `NSWindow`，窗口间露出真实 macOS 桌面；A/B 可控回放、C 常驻仅投屏）。桌面实窗验收、真机联调与签名分发尚未完成，详见[原生离线演示说明](docs/native-offline-demo.md)。

## 体验原型

克隆仓库后，在 Finder 中双击 [Flyn.html](docs/prototype/Flyn.html)。也可以单独复制这个 HTML 文件，无需安装依赖。GitHub 文件页用于查看源码。

- 点右上角「＋」体验 [iPhone 配置](docs/prototype/Previews/10-iPhone.png) 或 [Android 无线配对](docs/prototype/Previews/13-Wireless.png)。配对页点「填入示例」，请勿填写真实凭据。
- 在「＋」菜单选择 32 台，滚动或双指滑动翻页。双击一台手机放大，按 Esc 还原。鼠标移开时设备名称自动隐藏。
- 按 1、2、3 进入平铺、聚焦、总览。按住 Option 检查坐标。

[完整交互说明](docs/prototype/使用说明.md) · [翻页录像](docs/prototype/Previews/08-Swipe.mp4) · [品牌素材](docs/prototype/Brand/) · [架构说明](docs/architecture.md) · [原生离线演示说明](docs/native-offline-demo.md) · [技术验证进度](docs/validation/README.md) · [历次真机记录](docs/macos-development-plan.md#验证进度)

## 开发

### 统一检查入口（对齐 CI）

在仓库根目录通过 [Makefile](Makefile) 运行统一离线检查，与 [prototype.yml](.github/workflows/prototype.yml) 及 [native.yml](.github/workflows/native.yml) 共用同一组命令（不连接真机、不唤起桌面窗口、不触碰真实会话账本）：

```sh
# 一次运行全部离线检查（原型校验 + 本地文档链接 + FlynKit 离线单测 + 原生无签名构建）
make check

# 按需运行分项
make check-prototype          # 校验离线原型单文件一致性（支持 FLYN_HEADLESS_SHELL）
make check-docs               # 校验根目录与 docs/ 下全部本地 Markdown 链接
make test-flynkit             # 运行 FlynKit 全部 Swift 6 离线单测（支持 FILTER=<测试名>）
make test-flynkit-tsan        # 在 ThreadSanitizer 下运行 FlynKit 离线并发单测（默认 DeviceCoreTests，支持 FILTER=<测试名>）
make build-native             # 无签名构建 macOS 原生 App（Debug / arm64）
make check-native             # 运行原生 CI 全部步骤（test-flynkit + build-native）
```

### 原生 macOS 客户端（离线独立多窗口三路演示）

原生工程位于 [App/Flyn](App/Flyn/) 与本地 Swift Package [Packages/FlynKit](Packages/FlynKit/)，工程配置由 [project.yml](project.yml) 生成 [Flyn.xcodeproj](Flyn.xcodeproj)。当前基线为 Apple Silicon (`arm64`)、macOS 15.0（开发暂定）、Swift 6.0 严格并发模式，默认无 Team ID、不写入未定 entitlement、0 个内嵌第三方二进制。

在仓库根目录运行以下离线验证与无签名构建命令（不连接真机、不打开桌面窗口、不触碰真实会话账本；仅证明纯逻辑/无头回归，不替代真实桌面实窗验收或真机联调，分栏边界见[原生离线演示说明](docs/native-offline-demo.md#4-验证范围严格区分)）：

```sh
# 运行 FlynKit 全部 Swift 6 离线单元测试（显式禁用 env 门控真机、桌面实窗与有控输入入口）
env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
  -u FLYN_LIVE_DESKTOP_METAL_VALIDATION -u FLYN_LIVE_ANDROID_FORMAL_ACCEPTANCE \
  -u FLYN_LIVE_ANDROID_CONTROL_AUTHORIZED -u FLYN_LIVE_ANDROID_TEST_PAGE_COLLECTOR -u FLYN_LIVE_ANDROID_TARGET_FINGERPRINT -u FLYN_LIVE_ANDROID_RUN_FULL_SUITE \
  FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
  FLYN_LIVE_DESKTOP_METAL_VALIDATION=0 FLYN_LIVE_ANDROID_FORMAL_ACCEPTANCE=0 \
  swift test --package-path Packages/FlynKit

# 仅运行 FLYN-006 新窗口防重入、零二次缩放与 HUD 实窗避让回归集
env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
  FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
  swift test --package-path Packages/FlynKit --filter FLYN006Round6RegressionTests

# 仅运行独立无边框多窗口与原图几何校准回归集（含 1881x826 / 1512x893 / 1920x1080 实测）
env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
  FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
  swift test --package-path Packages/FlynKit --filter IndependentBorderlessWindowsTests

# 仅运行 FLYN-006/007 并发屏障、列表撤权、按窗不可变截图回调与弹层隔离回归集
env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
  FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
  swift test --package-path Packages/FlynKit --filter FLYN007

# 仅运行 FLY-004 原生窗口显示/缩放、设备切换、断线提示与关闭重开离线回归集
make test-flynkit FILTER=FLY004NativeWindowOfflineRegressionTests

# 仅运行 FLY-005 Android USB 投屏原生接入离线验收套件（发现授权分流、首帧/旋转离屏渲染、重连迟到帧丢弃与资源释放）
make test-flynkit FILTER=AndroidUsbNativeIntegrationOfflineTests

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

[Source](docs/prototype/Source/) 是原型的修改入口。[QA](docs/prototype/QA/) 保存检查脚本和原型阶段的历史记录。原生端当前已完成离线三路回放骨架（见上文构建与测试命令及[原生离线演示说明](docs/native-offline-demo.md)），后续按[开发方案](docs/macos-development-plan.md)推进桌面实窗验收以及 Android、iPhone 真机接入，具体边界见[开发约定](AGENTS.md)。

## 分发

尚未选定开源许可证。发布前需确认代码、品牌、壁纸和示例照片的授权范围，并核对拟随 App 分发的第三方组件及其许可。
