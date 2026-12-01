# rex-blockyank

Zero-dependency pure-Lua [Rex](https://www.superlogical.com/rex) plugin that copies **agent-ready pane references** (and optional screen snapshots) straight to your system clipboard.

Paste a single line into any coding agent (`agy`, `claude`, `codex`, `kimi`, `opencode`, `pi`, …) and it can inspect the exact cross-session / inactive-tab pane and tail its verified conversation transcript on the very first tool call — with zero exploratory `rex` queries and zero >1 MB scrollback blowups.

```text
[rex: work/服务端 #2 | claude | read screen: `rex capture -s block:00000000-0000-4000-8000-000000000009 -b block:00000000-0000-4000-8000-000000000009 --trim | tail -n 80` | transcript: /Users/you/.claude/projects/-Users-you-dev-demo-app/66666666-6666-4666-8666-666666666666.jsonl (2362L, read tail)]
```

## Why

- **Instant cross-session picker (~4–7 ms)**: Uses Rex's native `rex.ui.pick` (API rev 17+) with hybrid eager `process` enrichment (automatically degrades past `eager_process_limit`) and post-select lazy transcript resolution.
- **Unambiguous cross-session targeting**: Emits both `-s <full_block_id> -b <full_block_id>` and `| tail -n 80`, surviving session renames, tab transfers, inactive tabs, unfocused splits, and multi-megabyte scrollback buffers.
- **Pre-verified transcripts**: Resolves live agent sessions via OSC 7577 (`program_resume_records`) with `lsof` / `ps` fallbacks, verifies the transcript file on disk, and appends exact line counts (`(<N>L, read tail)`) using absolute paths (never `~`, which breaks agents whose file tools reject tilde paths).
- **100% pure Lua 5.1 / gopher-lua**: No Python, Node.js, `jq`, Raycast, Hammerspoon, or macOS Accessibility permissions.

## Installation

### Manual (`git clone`)

```sh
git clone https://github.com/xiahuaaaa/rex-blockyank ~/.config/rex/rex-blockyank
```

Add to `~/.config/rex/init.lua`:

```lua
require("rex-blockyank").setup({
  keys = {
    pick = "alt+cmd+c",
    current = "alt+cmd+y",
    snapshot = "alt+shift+cmd+y",
  },
})
```

Then run `rex config check && rex config reload`.

### Amber

```lua
{
  "xiahuaaaa/rex-blockyank",
  main = "rex_blockyank",
  opts = {
    keys = {
      pick = "alt+cmd+c",
      current = "alt+cmd+y",
      snapshot = "alt+shift+cmd+y",
    },
  },
}
```

### lazy.rex

```lua
{
  "xiahuaaaa/rex-blockyank",
  main = "rex_blockyank",
  opts = {
    keys = {
      pick = "alt+cmd+c",
      current = "alt+cmd+y",
      snapshot = "alt+shift+cmd+y",
    },
  },
}
```

> All keybindings are **strictly opt-in** (`keys = nil` by default). You can also skip `opts.keys` and bind actions manually with `rex.bind("alt+cmd+c", "blockyank_pick")`.

## Actions

Every action is registered in Rex's command palette (and can be bound to any key chord):

| Action | Command Palette Title | Description |
| --- | --- | --- |
| `blockyank_pick` | `BlockYank: Copy Pane Reference…` | Fuzzy-pick any terminal pane across all sessions and copy its reference |
| `blockyank_current` | `BlockYank: Copy Focused Pane Reference` | Instantly copy the focused pane's reference without opening a picker |
| `blockyank_pick_multi` | `BlockYank: Copy Multiple Pane References…` | Multi-select panes (`Cmd+Return` to confirm) and copy newline-joined references |
| `blockyank_snapshot` | `BlockYank: Copy Focused Pane Screen Snapshot` | Copy the last `snapshot_lines` lines wrapped in `<rex-screen target="...">...</rex-screen>` |

## Configuration

| Option | Type | Default | Description |
| --- | --- | --- | --- |
| `capture_lines` | `integer` | `80` | Line count used in `| tail -n <N>` (80 keeps wide terminals under 10 KB inline limits) |
| `snapshot_lines` | `integer` | `60` | Trailing line count copied by `blockyank_snapshot` |
| `include_transcript` | `boolean` | `true` | Append verified absolute `transcript: <path> (<N>L, read tail)` when an agent session is detected |
| `include_cwd` | `boolean` | `false` | Append `cwd: <abs_path>` after `read screen:` (opt-in; helpful for frontier models when asking about working dirs) |
| `format` | `string \| function` | `"agent"` | `"agent"`, `"compact"`, `"snapshot"`, or custom `function(info, opts) -> string` |
| `eager_process_limit` | `integer` | `80` | Max terminal blocks for eager `process` RPC before opening the picker; larger workspaces auto-degrade to view-only metadata |
| `clipboard_cmd` | `string \| table \| nil` | `nil` | Explicit clipboard command override (e.g. `{ "/usr/local/bin/my-clip", "--utf8" }`) |
| `keys` | `table \| nil` | `nil` | Opt-in keymap table with optional keys `pick`, `current`, `pick_multi`, `snapshot` (`false`/`nil` skips binding) |

## Supported Coding Agents

| Agent | Session ID Resolution Order | Verified Transcript Path |
| --- | --- | --- |
| **Antigravity (`agy`)** | OSC 7577 → `lsof` (`presence/<uuid>.lock` catches `/new`, then `brain/<uuid>` with child→root mapping) → `ps` | `~/.gemini/antigravity-cli/brain/<uuid>/.system_generated/logs/transcript.jsonl` |
| **Claude Code (`claude`)** | OSC 7577 → `ps` → `lsof` | `~/.claude/projects/<encoded_cwd>/<uuid>.jsonl` (handles `.`/`/` → `-` encoding, APFS `/volumes` case mismatch, and bounded `-maxdepth 2` lookup) |
| **Codex (`codex`)** | OSC 7577 → `ps` → `lsof` | `~/.codex/sessions/YYYY/MM/DD/rollout-*-<uuid>.jsonl` |
| **Kimi (`kimi`)** | OSC 7577 → `ps` → `lsof` | `~/.kimi-code/sessions/<wd>/session_<uuid>/agents/main/wire.jsonl` (strictly scoped to `session_<uuid>` at `-maxdepth 2`) |
| **Pi (`pi`)** | OSC 7577 → `ps` → `lsof` | `~/.pi/agent/sessions/<encoded_cwd>/*<uuid>.jsonl` |
| **OpenCode (`opencode`)** | OSC 7577 → `ps` → `lsof` | Emits screen-only reference unless a `.jsonl` transcript exists on disk |

## Cross-Platform Clipboard Notes

- **macOS**: Invokes `/usr/bin/pbcopy` with `env = { LC_ALL = false, LC_CTYPE = "UTF-8", LANG = "en_US.UTF-8" }`. Rex Server runs under minimal `launchd` env where unset `LANG` causes `pbcopy` to silently wipe non-ASCII UTF-8 input to 0 bytes while still exiting `0` — this override fixes it deterministically.
- **Linux / FreeBSD**: Tries `wl-copy` → `xclip -selection clipboard` → `xsel --clipboard --input` with `stdout = false, stderr = false, timeout = 3` so forked selection-owner daemons never stall pipe EOF.
- **Windows / WSL**: Tries UTF-8 `powershell.exe` `Set-Clipboard` → `clip.exe` (WSL also falls back to Wayland/X11).
- **Headless / Remote Servers**: Set `clipboard_cmd` to a custom bridge script if no local system clipboard is available.

## Running Tests

The offline regression suite requires zero external dependencies and runs directly inside Rex's embedded Lua 5.1 engine:

```sh
rex do tests/run.lua
```

## License

MIT — see [LICENSE](LICENSE).
