# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## 项目是什么

RideCPP 是一个 macOS 原生 C++ IDE，面向算法题和课程作业这类单文件场景：SwiftUI 应用外壳 + AppKit `NSTextView`（TextKit 1）编辑内核，直接调用本机 `clang++`/`g++` 编译运行，用 clangd 提供补全、诊断、悬停、跳转、重命名，用本地 Ollama 模型（FIM 格式）做行内续写。

工程由 **XcodeGen** 从 `project.yml` 生成，要求 macOS 14+、Swift 5、Xcode 命令行工具。`AGENTS.md` 是项目硬性规则的权威版本（模块边界、稳定版保护、验证流程、各功能的血泪教训），`ax.md` 是多代理并行时的文件认领板。

## 常用命令

```bash
make generate   # 改过 project.yml 后必须执行
make build      # 产物：build/Build/Products/Debug/RideCPP.app
make run        # 构建并启动
make test       # build-for-testing + xcrun xctest 跑四个测试 bundle
make selftest   # RIDECPP_SELFTEST=... 驱动真实 app 做端到端验收
make verify     # build + test + selftest + scripts/smoke.sh
swiftlint lint # 提交前必须；目标是 0 error / 0 warning
```

跑单个测试（`xcodebuild test` 在本机会因 "Pseudo Terminal Setup Error" 失败，不要用）：

```bash
xcrun xctest build/Build/Products/Debug/EditorCoreTests.xctest -XCTest EditPlannerTests/testAutoIndent
```

给用户试用：`make install-test`，装成独立的 `/Applications/RideCpp-Test.app`（独立 bundle id，与稳定版设置隔离）。**不要执行 `make install RELEASE=1`**，那会覆盖用户的稳定版。日常验证一律跑 Debug 构建。

构建约束：全局需要 `-Xfrontend -disable-sandbox`（本机宏插件沙箱限制）；模块缓存被 Makefile 重定向到 `build/ModuleCache`（本机 `$TMPDIR` 不可写）。两者都已写在 `project.yml` / `Makefile`，不要去掉。

## 架构

严格的单向依赖，只能自上而下：

```
RideCPP（SwiftUI：AppState / 视图 / 菜单 / 设置 / SelfTest）
   ↓
EditorWindow（AppKit 视图层：EditorEngine / CodeTextView / 补全面板 / 行号 / 高亮 / 主题 / inlay hints）
   ↓
EditorCore（纯逻辑，禁止 import AppKit：词法、编辑规则、查找、补全、符号、clangd 会话）
   ↑
BuildKit（编译运行、工具链、PTY、诊断解析、更新下载）

PluginCore（插件 ABI / 加载器 / 安装器 / 索引 / 主题，不依赖上面任何模块）
   ↑ 被 EditorWindow 与 BuildKit 引用
```

- **EditorCore 里出现 `import AppKit` 视为错误。** 编辑规则（`EditPlanner`）、查找（`TextSearch`）、调用上下文（`CallContext`）、词法（`CppLexer`）、坐标转换都是纯函数，能脱离窗口单测；新逻辑优先放这里而不是视图里。
- **每个标签页一个 `EditorEngine`**：它持有 `CodeTextView`、`NSScrollView`、`LineNumberRuler`、`SyntaxHighlighter`，因此光标、滚动位置和撤销历史天然按标签隔离。`DocumentModel` 把引擎、`UndoManager`、文件状态和脏标记包在一起。
- **`AppState` 是 `@MainActor` 单例**，菜单命令都打到它。它已接近 SwiftLint 的文件/类型长度上限，新功能写进扩展文件（`AppStatePrediction` / `AppStateDiagnostics` / `AppStatePluginUI`），不要继续往主文件堆；`@Published` 存储属性只能留在主类。
- **语义能力**：`EditorCore/LSP/ClangdSession` 管理 clangd 子进程；`SemanticCompletionProvider` 负责补全/参数提示/重命名等请求；`InlineSuggestion` + `OllamaClient` 负责本地模型续写。UI 接线在 `RideCPP/AppStatePrediction.swift` 与 `EditorWindow` 的面板里。
- **编译运行**：`BuildService` 只编译当前文件（未保存的标签先写 scratch 文件）；`InteractiveProcess` 用 PTY 运行程序，所以提示语即时出现、运行中可输入；`DiagnosticsParser` 把 clang/gcc 输出解析成可点击问题。编译器日志只进问题列表，终端框只显示程序自己的 I/O。
- **插件**：`PluginCore` 定义两个 C 符号（`ridecpp_plugin_entry` / `ridecpp_plugin_command`），全部用 JSON 交换；`PluginUI` 是插件可用的 UI ABI。插件注册表、文档和示例已移出本仓库，见 RideCPP-Plugins。
- **自测**：`RideCPP/SelfTest*.swift` 在 `RIDECPP_SELFTEST` 环境变量下跑端到端检查；测试若打开文件必须自己 `state.close(document:)` 清理。

## 不显然但必须遵守的约束

- **提交**：普通改动直接提交 main，不开 PR；只有插件相关工作走 RideCPP-Plugins 仓库的 PR。
- **不碰稳定版**：开发和自动化只跑 Debug 构建或 `RideCpp-Test.app`。
- **inlay hints 会往文本里插 `￼` 附件**：所有同步/保存/发 clangd 的路径必须读 `CodeTextView.currentSourceText()`（`DocumentModel.text` 已转发到它），绝不能读 `textView.string`。编辑前必须先移除标签，否则偏移全错。
- **诊断显示延迟 600ms，但 ⌥F 快速修复必须查询尚未绘制的诊断**，否则会误报“先把光标放在标红的位置上”。
- **clangd 细节**：补全按 `sortText`（作用域距离）排序；首次请求可能为空，必须重试一次；重命名结果要按解析后的真实路径去重，并且做成一次撤销。
- **插件加载**：绝不 `dlclose`（Swift dylib 卸载后运行时仍会回收元数据并 abort）；ABI 版本不匹配直接拒绝；加载失败自动禁用并记录原因。`CommandMenu` 不能放在 `if` 里，否则主菜单重建时断言崩溃。
- **行内续写只允许本地模型一个来源**，必须用 FIM 格式、`num_ctx` 至少 2048，建议静默失败；续写可以跨行（最多 3 个完整语句 / 6 行 / 400 字符），灰字只画不插入，Tab 才插入。
- **改动必须验证**（`make test` + `make selftest`），状态、徽章和提交信息不得虚报。

## 多代理协作

在本仓库并行工作时，先读 `ax.md`：热点文件要认领，记录必须署 `[dsh]` / `[wbd]`，不要修改对方署名的条目。没有列出的文件先到先得，但要先加到认领表。
