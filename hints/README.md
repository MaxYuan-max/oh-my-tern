# Tern 屏幕提取（hints）

类似 Kitty `kitten hints` / Vimium 的键盘快速跳转器：从当前聚焦 pane 提取 **路径**、**链接** 和 **Session 恢复命令**（`pi --session`、`claude --resume`、`codex resume`），按屏幕从下往上（最近出现优先）去重，直接在终端文字原位置叠加高对比度单键字母标签（`a`、`s`、`d`、`f`…），一按即复制、写入终端或打开；也支持按 `/` 随时切入居中搜索列表。

## 入口与快捷键

- 命令面板：**提取屏幕内容（路径／链接／Resume）**（action：`plugin.hints.pick`）
- 默认快捷键：`ctrl+shift+h`（可在 `settings.json` 的 `keybinds` 中覆盖为任意快捷键）
- Carly 导出：`extract()`

## 两种模式（自动切换）

### 1. 就地叠标模式（默认，普通终端屏幕）
- 终端文字原地不动，每条匹配项上方直接绘制按类型着色的下划线高亮（绿=路径、蓝=链接、橙=Resume）与金色主键区字母标签（`a` `s` `d` `f` `g`…，超过 26 项自动生成无前缀冲突的两位标签）。
- **单键直选**（无需 `⌘`/`⌃`、无需回车）：
  - 直接按字母键（如 `a` / `s` / `d`）：执行当前动作（默认**复制**）并立即关闭
  - `⇧ + 字母`：快速**打开**链接/文件（`cx:open`）或**执行** Resume 命令
  - `Space` 或 `1` / `2` / `3`：切换默认动作（`1 复制` / `2 写入终端` / `3 打开 / 执行`）
  - 鼠标悬停预览完整内容、单击直接触发
  - `/`：随时切换到居中列表搜索模式
  - `Esc` 或点击空白处：退出

### 2. 列表搜索模式（按 `/` 切换，或在 TSP 界面 / 向上翻看历史 / 非终端块时自动启用）
- 打开即聚焦搜索框，支持空格分词过滤、分类标签（`全部` / `Resume` / `链接` / `路径`，`⌃←`/`⌃→` 切换）、`↵` 复制、`⌃↵` 写入终端、`⌘↵` 打开/执行、`⌘1-9` 快选。

## 提取规则

1. **Session 恢复命令（Resume）**：`pi --session <id|path>`、`claude --resume <id|"name">`、`codex resume <id>`
2. **链接（Link）**：`https://`、`http://`、`ssh://`、`file://`、`ws://`、`wss://`、`ftp://`（自动括号配对与剥离中文标点）
3. **路径（Path）**：绝对/相对路径、隐藏路径、常见代码/配置/日志文件名，保留 `:line` / `:line:col` 后缀，过滤斜杠命令、分数、IP:端口及纯域名

## 安装与测试

需要 Tern 1.0.2 或更高版本。

```sh
tern plugin install github.com/MaxYuan-max/oh-my-tern/hints
luajit tests/test_extract.lua
tern plugin test .
```
