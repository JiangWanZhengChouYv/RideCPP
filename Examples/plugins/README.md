# 插件示例

可以直接编译的插件源码。`RideCPP` 不会把它们打进应用包 —— 放在这里只是为了让人拿到
能跑的完整例子。

| 目录 | 演示什么 |
|---|---|
| `hello/` | 加两个菜单命令：转大写、数字数 |
| `midnight/` | 一套完整的深色配色（21 个颜色） |

## 编译

```bash
cd Examples/plugins/hello && ./build.sh
```

产出 `hello.dylib`，和同目录的 `plugin.json` 一起放进：

```bash
~/Library/Application Support/RideCPP/Plugins/com.ridecpp.hello/
```

## 发布到市场

市场里的插件是打包成 zip 挂到 GitHub Release，见仓库根目录的 `PLUGINS.md`。
