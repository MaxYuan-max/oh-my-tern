# Tern 智能分屏（smart-split）

`ctrl+shift+enter`（可在 `settings.json` 的 `keybinds` 里覆盖）把聚焦窗格一分为二，结合真实终端行列数与分屏树结构自动选择方向，并在同向连分时自动均分。

## 规则

- 通过 `tern ctl state` 读取聚焦窗格的真实终端行列数（`cols` / `rows`）；非终端块（浏览器、文件、Git、画布等）则结合视口尺寸、分屏树占比与字号/行高设置估算。
- 结合 `cx.session:layout(tab)` 识别当前窗格所在的同向分屏链，预测分屏（及同向均分）后的单窗格行列数 `next_cols` / `next_rows`，并按可读性底线（`MIN_COLS = 72`、`MIN_ROWS = 20`）决策：
  - 仅一个方向能保持在可读底线之上 → 选该方向（例如 16:9 / 3:2 竖屏上，前两次分屏保持上下叠放至 3 层等分，第 4 个窗格起切为左右分屏，避免过早切出 45–55 列的窄条）。
  - 两个方向均满足底线 → 按相对 `80×24` 理想终端比例的余量（`next_cols / 80` vs `next_rows / 24`）择优（例如 16:9 / 3:2 横屏先左右分、带鱼屏可自动分出 3 等宽列）。
  - 两个方向均低于底线 → 按终端自然长宽比（`cols / rows >= 3.0`）决定方向，避免把方窗格硬切成过窄竖条。
- **同向连分自动均分**：沿当前所在同向分屏链继续新增窗格（2→3、3→4 等）时自动调用 `cx.layout:even(tab)` 均分（如竖屏三等分，而非 `50% / 25% / 25%`）；正交方向分屏则保留已有手动比例。
- **关闭窗格自动重平衡**：关闭平铺窗格（`pane_closed`）后，若所在标签页仍剩至少 2 个平铺窗格，自动调用 `cx.layout:even(tab)` 重平衡剩余窗格（例如 3 等分关掉 1 块后自动恢复 `50% / 50%`）；关闭浮动窗格（PiP）或停靠窗格不会干扰底层布局。
- 通过原生分屏命令执行，保留 Tern 的主机、工作目录和新块偏好；远端 pane 也分在远端并在 `pane_created` 后完成均分。

## 安装

```sh
tern plugin install github.com/MaxYuan-max/oh-my-tern/smart-split
```

然后在 `settings.json` 绑定按键：

```json
{ "keybinds": { "ctrl+shift+enter": "plugin.smart-split.split" } }
```

## 测试

```sh
luajit tests/test_decide.lua
```
