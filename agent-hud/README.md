# agent-hud（Agents 面板）

复刻 Tern 原生 Agents HUD 的插件：基于 Tern 1.0.2 的 `overlay.panel` 无 pane 窗口挂载，在右上角常驻悬浮列出各窗格里的 agent（本窗口与其它会话），显示状态、已运行时长与位置（Here / Tab N），点击行跳转到对应窗格，底部可直接新建 agent。

## 安装

需要 Tern 1.0.2 或更高版本。

```sh
tern plugin install github.com/MaxYuan-max/oh-my-tern/agent-hud
```

## 使用

- 快捷键或动作 `plugin.agent-hud.toggle`：打开 / 关闭右上角常驻悬浮面板（可在 `settings.json` 的 `keybinds` 绑定，例如 `"ctrl+shift+a": "plugin.agent-hud.toggle"`）。
- 小组件栏里的 `Agents 面板` 小组件：显示运行中的 agent 数，点击同样打开 / 关闭悬浮面板。
- 常驻特性：不占 pane、不进分屏树、切 Tab 不隐藏、不抢终端键盘焦点；点击卡片右上角 `×` 或再次触发 toggle 可关闭。

## 效果对照（与原生 HUD）

| 原生 | 本插件 |
|---|---|
| Working 计数、分组行、进度条 | 有（Working / Waiting on you / Done / Idle，进度条 = working / done 占比） |
| 标题 + 子标题、已运行时长 | 有（时长 = `pane.running.ms`；窗格不报时长则为首次观察到该 agent 至今，用 `kv.json` 记住） |
| Here / Tab N 位置 | 有（同 tab 显示 Here，否则 Tab 序号；当前聚焦行高亮） |
| 点击 agent → 跳转 | 有（`layout:focus`，面板保持常驻便于连续切换） |
| + New agent | 有（`cx.agents:start`，cwd 取聚焦窗格，Esc 或点外部取消） |
| 玻璃质感无 pane 浮窗、原生图标 | 有（`overlay.panel` + `--pop-filter` 液态玻璃，`pi-mark` / `app-claude` / `app-codex` 原生图标） |

## 实现要点

- 数据：`cx.agents:list()`（跨会话，含 `state`/`title`/`program`/`cwd`/`tab`）+ `cx.session:panes()/tabs()`。
- 形态：`tern.ui.mount("agents-hud", { slot = "overlay.panel", model = ... })`，通过 `[ui.main]` 独立渲染，增量 `tern.ui.update` 刷新，不创建 canvas pane，也不再通过 `cx.layout:float` 借 PiP 模拟。
- 刷新：`agent_state` / `agent_finished` / `pane_*` / `focus` 事件 + 2 s 定时器更新 model，`tern.chrome.refresh()` 同步小组件。
- 命令面板：`Agents 面板` 命令默认 `available = false`，不占面板行；通过小组件点击或 `keybinds` 里的 `plugin.agent-hud.toggle` 触发。

## 测试

```sh
tern plugin test ~/src/oh-my-tern/agent-hud
```
