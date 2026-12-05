# 插件注册表

`plugins/` 下的每个子目录是一个插件的**注册申请**。这里是插件的唯一入口：
`plugins.json` 索引由 CI 从这些文件生成，**人工不直接编辑索引**。

## 提交流程

1. Fork 本仓库
2. 新建 `plugins/<你的插件 id>/plugin.json`（见下方格式）
3. **在仓库根目录跑 `python3 scripts/build-plugin-index.py --write`**
4. 把 `plugins/<你的 id>/plugin.json` 和 `plugins.json` 一起提交
5. 提 PR —— CI 会校验格式、索引一致性、下载地址和校验和
6. 合并后用户在 RideCPP 的插件页里就能看到并安装

> 第 3 步不是可选的。索引必须与插件文件一致，否则 CI 会拒绝 ——
> 这条规则同时挡住了手工改索引。

## plugin.json 格式

```json
{
  "id": "com.example.format-plus",
  "name": "Format Plus",
  "version": "1.2.0",
  "author": "Example",
  "description": "Extra clang-format styles.",
  "repository": "https://github.com/example/format-plus",
  "entry": "format-plus",
  "download": {
    "url": "https://github.com/example/format-plus/releases/download/v1.2.0/format-plus.zip",
    "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
  },
  "capabilities": ["command", "formatter"]
}
```

### 字段

| 字段 | 必填 | 说明 |
|---|---|---|
| `id` | 是 | 反向域名格式，只能用小写字母、数字、`.`、`-`、`_`。**一旦发布不可更改** |
| `name` | 是 | 显示名称 |
| `version` | 是 | `主.次.修订`，如 `1.2.0` |
| `author` | 是 | 作者名 |
| `description` | 否 | 一句话说明 |
| `repository` | 否 | 源码仓库地址 |
| `entry` | 是 | 编译产物的模块名（`<entry>.dylib`） |
| `download.url` | 是 | **必须 HTTPS**，指向包含 dylib 的 zip |
| `download.sha256` | 是 | zip 的 SHA-256，64 位小写十六进制 |
| `capabilities` | 否 | 声明用到的能力 |

### 能力（capabilities）

| 值 | 含义 |
|---|---|
| `command` | 添加菜单项 / 命令 |
| `theme` | 提供配色 |
| `language` | 添加语言支持 |
| `formatter` | 格式化代码 |
| `build` | 影响构建流程 |

声明了才能用对应能力。**声明越少，审查越快。**

## 审查标准

CI 会检查格式，但**格式通过不等于代码安全**。人工审查关注：

1. **源码必须公开**。`repository` 指向的仓库要能看到对应版本的源码
2. **`sha256` 要与实际发布的 zip 一致**。CI 会下载并核对
3. **能力声明与实际行为相符**。声明 `theme` 却改了文件系统，直接拒绝
4. **不使用网络**。插件不能发起网络请求
5. **不执行外部进程**。不能调 `Process`

违反任一条会被拒绝，已合并的会被移除并记入 `plugins/REJECTED.md`。

## 插件更新

作者改自己目录下的 `plugin.json`（版本号、下载地址、sha256），提 PR。
合并后 CI 重新生成索引，用户在应用里看到「更新」按钮。

**不要新建目录**。同一个 `id` 只能有一个目录，CI 会拒绝重复。
改完同样要跑 `--write` 重新生成索引。
