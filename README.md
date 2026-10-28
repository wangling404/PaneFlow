# PaneFlow

原生 Swift/AppKit macOS 多窗格文件管理器。当前版本 **0.3.1**，支持多工作区、独立窗格标签页、列表/图标/分栏/画廊、系统标签、路径输入、文件操作和终端/编辑器入口。

## 构建与运行

需要 macOS 13 或更高版本，以及 Xcode 或 Command Line Tools 中的 Swift 工具链。本机构建和运行验证使用 Apple Silicon；其他架构及旧版 macOS 尚未逐一验收。

```sh
git clone git@github.com:wangling404/PaneFlow.git
cd PaneFlow/PaneFlow
./scripts/build-app.sh
open dist/PaneFlow.app
```

生成的应用使用本机 ad-hoc 签名，没有 Developer ID 签名与公证。当前版本为开发预览版。

## 项目文件

- [应用说明、快捷键与边界](PaneFlow/README.md)
- [核心 API](PaneFlow/CORE-API.md)
- [测试与功能回归记录](PaneFlow/TEST-RESULTS.md)
- `PaneFlow/Sources/`：AppKit 界面与文件引擎
- `PaneFlow/Tests/`：文件引擎自动化测试
- `PaneFlow/Design/`、`PaneFlow/scripts/`：图标资源、应用元数据和构建脚本
- `research/`：功能比较、性能调查与设计说明

构建缓存、编译出的 `.app`、本机原始研究导出、截图和运行日志不上传。文档中指向 `research/evidence/` 的链接是本机历史证据，在此源码仓库中不包含对应文件；可运行以下命令重新生成自己的测试证据。

```sh
cd PaneFlow
./scripts/test-app.sh
```

0.3.1 本机验证为 19 项核心测试、147 项应用检查通过，其中包含 59 项新增回归检查。Spotlight 跨目录新标签检索仍有 1 项未确认；全局标签功能受系统索引范围和时延影响。
