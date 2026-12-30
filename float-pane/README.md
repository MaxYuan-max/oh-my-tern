# float-pane（居中 90% 悬浮窗格）

一键将当前分屏窗格切换为居中 90% × 90% 的悬浮窗格（真实终端行列同步重排）；切换 Session／主机／标签页时各自保持悬浮状态（切走自动隐藏、切回瞬间展开），仅在同一个标签页内将焦点切到其他窗格时自动放回原分屏位置。

## 安装

```sh
tern plugin install github.com/MaxYuan-max/oh-my-tern/float-pane
```

## 使用

- 命令面板（`⌘⇧P`）：**居中 90% 悬浮／放回原分屏**（action：`plugin.float-pane.toggle`）。
- 快捷键绑定示例（`settings.json` 的 `keybinds`）：
  ```json
  "ctrl+shift+w>f": "plugin.float-pane.toggle"
  ```
- 行为说明：
  - 当前标签页至少有 2 个分屏窗格时，触发命令会将聚焦窗格浮起为居中 90% × 90% 悬浮窗并保持焦点；
  - 再次触发命令，将其放回原分屏位置并还原原始分屏方向与比例、保留焦点；
  - 在**同一个标签页**内把焦点切到其他分屏窗格时，自动将该悬浮窗放回原分屏，且不抢回焦点；
  - 切换到其他 **Session、主机或标签页**时，当前悬浮窗会由 Tern 自动隐藏并保持悬浮状态，切回原标签页／Session 时瞬间继续以居中 90% 展开（且多个标签页／Session 可各自独立保持自己的悬浮窗）；
  - 切换到其他 macOS 应用（Tern 窗口失焦）不会触发归位；
  - 使用加载期静态样式（`float.css`）避免开关时全窗口样式重算：浏览器画中画（`.web`）与原生终端 PiP 的角落小窗预览态均不受影响，原生终端 PiP 聚焦输入时同样居中 90% 显示（切走焦点后仍缩回角落小窗，不自动归位）。

## 测试

```sh
python3 -m unittest discover -s tests -v
tern plugin test ~/src/oh-my-tern/float-pane
```
