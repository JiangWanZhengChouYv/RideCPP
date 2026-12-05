# 写一个 RideCPP 插件

插件是一个编译好的 `.dylib`，导出两个 C 函数：一个说明自己提供什么，一个执行命令。
它跑在 RideCPP 进程内，因此**能做任何主程序能做的事** —— 这也是下面安全条款存在的原因。

---

## 最小可用插件

一个文件 `main.swift`：

```swift
import Foundation

private func copyOut(_ text: String) -> UnsafePointer<CChar>? {
    let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: text.utf8.count + 1)
    _ = text.withCString { strcpy(buffer, $0) }
    return UnsafePointer(buffer)
}

@_cdecl("ridecpp_plugin_entry")
public func entry() -> UnsafePointer<CChar>? {
    copyOut(#"{"abi":1,"commands":[{"id":"upper","title":"转为大写"}]}"#)
}

@_cdecl("ridecpp_plugin_command")
public func run(_ input: UnsafePointer<CChar>?) -> UnsafePointer<CChar>? {
    guard let input,
          let data = String(cString: input).data(using: .utf8),
          let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let text = request["text"] as? String else {
        return copyOut(#"{"action":"none"}"#)
    }
    let object: [String: Any] = ["action": "replace", "text": text.uppercased()]
    let json = (try? JSONSerialization.data(withJSONObject: object))
        .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    return copyOut(json)
}
```

编译：

```bash
xcrun swiftc -emit-library -module-name upper -O main.swift -o upper.dylib
```

写 `plugin.json`：

```json
{
  "id": "com.example.upper",
  "name": "转为大写",
  "version": "1.0.0",
  "author": "你的名字",
  "description": "把整个文档转成大写。",
  "entry": "upper",
  "capabilities": ["command"]
}
```

放进插件目录：

```bash
mkdir -p ~/Library/Application\ Support/RideCPP/Plugins/com.example.upper
cp upper.dylib plugin.json ~/Library/Application\ Support/RideCPP/Plugins/com.example.upper/
```

重启 RideCPP，菜单栏的「插件」里会出现「转为大写」。

> 试用版（`/Applications/RideCpp-Test.app`）读的是
> `~/Library/Application Support/RideCpp-Test/Plugins`，两者互不干扰。

---

## 入口一：`ridecpp_plugin_entry`

无参数，返回一段 JSON 描述插件：

```json
{
  "abi": 1,
  "commands": [
    { "id": "upper", "title": "转为大写" }
  ]
}
```

| 字段 | 必填 | 说明 |
|---|---|---|
| `abi` | 是 | 协议版本。当前只能是 `1`，不认识的版本会被拒绝加载 |
| `commands` | 否 | 命令列表。纯主题类插件可以不给，或给空数组 |
| `commands[].id` | 是 | 插件内唯一，建议用短横线小写 |
| `commands[].title` | 是 | 菜单上显示的文字 |
| `commands[].shortcut` | 否 | 预留给快捷键功能，目前不生效 |

**声明了 `commands` 就必须导出 `ridecpp_plugin_command`。** 缺了会在加载时拒绝，
而不是等你点菜单才报错 —— 点开没反应比明确报错更糟。

---

## 入口二：`ridecpp_plugin_command`

接收一段 JSON，返回一段 JSON。

### 你收到的

```json
{
  "command": "upper",
  "text": "整个文档的内容",
  "caret": 42,
  "selectionLength": 0,
  "fileName": "HomeWork.cpp"
}
```

| 字段 | 含义 |
|---|---|
| `command` | 用户点了哪个命令（对应 `commands[].id`） |
| `text` | 整个文档 |
| `caret` | 光标位置（UTF-16 偏移） |
| `selectionLength` | 选中长度，`0` 表示没有选区 |
| `fileName` | 文件名，不含路径 |

**主程序只会给你这些。**

但这**不是沙箱** —— 插件跑在 RideCPP 进程内，是普通的 Swift 代码，技术上可以用
`FileManager`、`URLSession`、`Process`。下面「插件里写什么能用」列的不是被禁止的
操作，而是**不该做的**操作：做了不会报错，但审查时会被拒，而且用户安装时默认你
是安全的。

### 你要返回的

| 返回 | 效果 |
|---|---|
| `{"action":"replace","text":"新内容"}` | 整个文档被替换（一次撤销可回退） |
| `{"action":"message","text":"提示文字"}` | 不改文本，只在状态栏显示一条消息 |
| `{"action":"none"}` | 什么都不做 |

**未知的 `action` 会被拒绝**，不会静默无操作 —— 那样会让针对新版本写的插件看起来「能用但没效果」。

---

## 内存规则

返回的字符串由**插件**分配，RideCPP 会立刻复制走，但**不会释放**。

所以：申请了就不用管，泄漏一点比让主程序读到已释放的内存便宜得多。
反过来，**不要返回指向栈上或临时变量的指针** —— 那个内存函数返回时就没了。

```swift
// 正确：堆上分配，函数返回后仍然有效
let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: n)
```

---

## 插件里写什么能用

插件是 Swift，能 `import Foundation`，但**不要**用这些东西：

| 不要用 | 原因 |
|---|---|
| `Process` | 起子进程 = 执行任意程序 |
| 网络请求 | 插件不应偷偷联网 |
| 读写插件目录以外的文件 | 用户不理解一个「格式化」插件为什么碰 `~/Documents` |
| `exit()` | 会直接杀掉 IDE |
| 长时间循环 | 跑在主线程上，卡住整个界面 |

**这些技术上都能做到 —— 没有沙箱拦你。** 违反会被审查拒绝，已合并的会被移除。

要联网或读文件的插件，请在 PR 里说明理由 —— 可能被接受，但需要单独审查。

> 从市场以外装来的插件（手动放进 `Plugins/` 目录）**没有经过任何审查**。
> 它和你自己的程序有完全相同的权限，只装你信任的来源。

---

## 发布到插件市场

市场是一个 GitHub Release 加一份**只由 CI 生成**的索引。

### 步骤

1. 把 `plugin.json` 和 `<entry>.dylib` 打成一个 zip

   ```bash
   zip plugin.zip plugin.json upper.dylib
   shasum -a 256 plugin.zip
   ```

2. 传到 GitHub Release，拿到直链（**必须 https**）

3. Fork RideCPP 仓库，新建 `plugins/<你的 id>/plugin.json`：

   ```json
   {
     "id": "com.example.upper",
     "name": "转为大写",
     "version": "1.0.0",
     "author": "你的名字",
     "description": "把整个文档转成大写。",
     "entry": "upper",
     "repository": "https://github.com/you/ridecpp-upper",
     "download": {
       "url": "https://github.com/you/ridecpp-upper/releases/download/v1.0.0/plugin.zip",
       "sha256": "上一步算出来的校验和"
     },
     "capabilities": ["command"]
   }
   ```

4. 提 PR

### CI 会检查什么

| 检查 | 说明 |
|---|---|
| 目录名 == `id` | 不一致会拒绝（改 id 不改目录会静默产生孤儿条目） |
| `version` 是 `主.次.修订` | `1.0` 或 `v1` 不行 |
| `download.url` 是 https | 明文 http 会被中间人换包 |
| `sha256` 是 64 位十六进制 | 且下载后实际核对 |
| zip 里真的有 `<entry>.dylib` | 校验和只能证明「是这份字节」，不能证明「能用」 |
| dylib 里真的导出 `ridecpp_plugin_entry` | 缺了装上也加载不了 |

`plugins.json` **不要手改** —— 它由 CI 从 `plugins/` 生成，手改会被判为过期并拒绝。

### 更新插件

改你自己目录下的 `plugin.json`（版本号、下载地址、sha256），再提 PR。
不要新建目录，同一个 `id` 只能有一个。

---

## 排查

插件没出现在菜单里，先看 **设置 → 插件**：

| 显示 | 含义 |
|---|---|
| 红字「加载失败，已自动关闭：…」 | 加载时出错，具体原因就写在那行 |
| 正常显示但没有命令 | `entry` 返回的 `commands` 是空的 |
| 根本没列出来 | 目录名、`plugin.json` 位置或 JSON 格式有问题 |

**加载失败的插件会被自动关闭**，不会每次启动都崩 —— 修好后重新打开开关就行。

常见原因：

- `entry` 字段和实际文件名对不上（`entry: "upper"` 要求文件叫 `upper.dylib`）
- 少了 `@_cdecl`，符号名不对
- 声明了命令但没导出 `ridecpp_plugin_command`

---

## 完整示例

仓库里有一个可编译的完整例子：

```
Resources/Docs/plugin-example/
├── main.swift     两个命令：转大写、数字数
├── plugin.json
└── build.sh       一条命令编译
```

```bash
cd Resources/Docs/plugin-example && ./build.sh
```

---

## 协议版本

当前 `abi: 1`。

协议会向后兼容地扩展（新增可选字段），但**不兼容的改动会升主版本号**，旧插件被拒绝加载并在插件页说明原因 —— 不会让它带着错误的假设继续运行。
