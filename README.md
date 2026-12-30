# oh-my-tern

Tern plugins, each one a directory with its own `plugin.toml`.

## Plugins

| Plugin | What it does |
| --- | --- |
| [connection-status](./connection-status) | How each remote pane is connected (SSH-framed UDP tunnel, direct UDP or relay) with a latency widget (text/graph/bar/ring, 10-minute history), plus a memory widget and card that follow the native one. Hosts come from a local `hosts.json` |
| [agent-hud](./agent-hud) | A persistent floating **Agents** panel (`overlay.panel`, Tern 1.0.2+): state, elapsed time and location for every agent across tabs, with a row click that focuses its pane and a New agent button |
| [hints](./hints) | Kitty-style in-place terminal hints (`overlay.modal`): paints single-key home-row badges (`a`, `s`, `d`…) directly over paths, links and resume commands (`pi --session`, `claude --resume`, `codex resume`) to copy, write-to-terminal or open/run, with `/` switching to a searchable list modal |
| [smart-split](./smart-split) | Split the focused pane using real terminal cols/rows and split-tree awareness to keep readable dimensions (pairs with Tern's native `balance_splits`) |
| [float-pane](./float-pane) | Toggle the focused split pane as a centered 90% × 90% floating pane (with real PTY resize): persists per tab across tab/session/host switches and auto-docks back to its original split when focus moves to another pane in the same tab |

## Install

Requires Tern 0.9.27 or newer (`tern --version`).

```sh
tern plugin install github.com/MaxYuan-max/oh-my-tern/connection-status
```

To work on a plugin in place instead:

```sh
tern plugin link ~/src/oh-my-tern/connection-status
```

Then run **Edit widgets…** from the palette to place a widget in the widget bar.

`connection-status` keeps its host list out of the repository: copy
`connection-status/hosts.example.json` to
`~/Library/Application Support/Tern/plugin-data/connection-status/hosts.json`
and fill in your own SSH destinations and tunnels. See its README for the
field reference.
