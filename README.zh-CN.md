# Photo Search

[English](README.md) · **简体中文**

一个面向 Apple Photos 照片库的本地优先语义搜索工具。

## 演示

不必记住日期或文件名，只需描述你记得的内容：人物、场景、画面文字，或者关于那个瞬间的一句话。

![Photo Search 演示](docs/photo-search-demo.webp)

## 让 AI Agent 帮你构建与安装

从源码构建原生 SwiftUI 应用、配置 Python 后端与本地向量索引以及安装后台服务步骤较多——直接把下面这段话发给 **Claude Code、Codex、Cursor 或任意编程 Agent**：

```text
帮我在 Mac 上拉取、构建并配置 https://github.com/Popcornnnnnnnn/photo-search。按仓库里的 README.zh-CN.md 和 backend/README.md 执行：构建 macOS SwiftUI 应用，创建 Python 后端虚拟环境并跑通测试与 `photo-search doctor`，安装后台服务，只在需要我授予 Apple Photos 权限或在设置中选择模型服务时停下来提示我。
```

本仓库包含产品的两个组成部分：

- `Sources/`、`Tests/`、`Package.swift` 和 `scripts/`：原生 SwiftUI macOS 应用。
- `backend/`：PhotoKit 导出、Apple Vision OCR、模型标注、SQLite 索引、本地图片/文字向量、混合检索和后台服务。
- `~/Library/Application Support/PhotoSearch/`：私有运行数据、预览图、模型服务配置、任务状态和日志。

Apple Photos 是原始资料的唯一来源。Photo Search 只读取照片库，不修改或删除其中的项目。使用 **Open in Photos** 在照片应用中管理原片；Review 中的标记只是本地提醒。索引为每个已索引的版本保留一份预览，播放视频时从 Photos 读取，索引视频时仅使用临时副本。迁移不会自动删除旧缓存。

<details>
<summary><strong>手动构建应用与后端配置步骤（供 Agent 或手动排查参考）</strong></summary>

## 构建应用

```bash
swift test
scripts/build_app.sh --version 0.1.0 --build <build-number>
open "dist/Photo Search.app"
```

## 运行后端

```bash
cd backend
.venv/bin/python -m unittest discover -s tests
.venv/bin/photo-search doctor
scripts/install_background_services.sh
```

后台服务：

- `com.popcornnn.photo-search.worker`
- `com.popcornnn.photo-search.network`

应用的 **Settings → Models** 页面用于管理本地或云端 OpenAI-compatible 模型服务。Endpoint 和模型配置保存在私有运行目录中，API Key 保存在 macOS Keychain 中。

CLI 和索引流程详情见 [backend/README.md](backend/README.md)。

</details>

## 搜索和浏览

按 **Return** 或点击搜索箭头提交查询。输入过程中只编辑草稿，不启动搜索；
分类和时间范围筛选作用于上一次已提交的查询。两种提交入口使用同一套文字与
视觉排名。视觉助手超时或失败时回退到文字结果，下一次搜索可以重新启动助手。

日历菜单提供 **不限日期、最近 30 天、今年、去年**，按本地日历计算。
没有拍摄日期的项目仅在“不限日期”下显示。图库每次加载 200 项；
**加载更多**、大图中的下一张和 **Locate in Library** 会按需加载后续页面。
后台只在索引有已提交的变更时刷新，并保留已经加载的页面范围。

结果卡片标明文字匹配、画面相似或视频描述匹配，表示检索依据，
不代表置信度或对画面事实的确认。每个视频仍作为一个完整结果返回。
应用直接读取 SQLite，并通过本地子进程运行视觉搜索，不再依赖 Web 服务。

**Settings → Indexing** 分别展示文字、视觉和视频索引覆盖率。
等待下一批、状态过期、部分项目跳过和失败有不同标识；未知数量显示为“—”。
长时间处理中的后台任务每 30 秒刷新一次心跳。

## 验证和本地检查点

Swift 和后端测试均纳入 CI，两端共用合成检索样例：
`Tests/LiquidGlassDemoTests/Fixtures/search-ranking.json`。
这些样例不需要访问照片库、私有数据或下载模型。
Application Support 下的私有运行数据不纳入 Git。

当前 `origin` 是公开仓库；按项目约定，本地检查点不推送到该远端。
