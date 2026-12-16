# cc.nvim

A neovim-native coding agent wrapper.
Works with Claude Code and Codex CLIs.
Replaces TUI with a vertical split:

- foldable tree display of chat and tool calls
- editable markdown prompt buffer

Both are native neovim buffers.

<img src="assets/demo-screenshot.png" alt="cc.nvim screenshot1" width="800">
<img src="assets/cc-nvim.png" alt="cc.nvim screenshot2" width="800">

## Why

- I love neovim and dislike TUIs.
- I just wanted a simple markdown buffer to edit my prompts in, with all the key bindings I'm used to.
- I like the foldable tree as a way of visualizing agent sessions.
- I'm obsessed with customizing my workflows. I hated having little control over the TUI.

Additionally, there were some issues with claude code when I built this,
(that may be out-of-date today):

- **Scrollback:** Since the TUI switched to an alternate screen
  buffer ([#42670](https://github.com/anthropics/claude-code/issues/42670),
  [#28077](https://github.com/anthropics/claude-code/issues/28077)), you can't
  scroll up to read earlier messages — even ten messages back. And even if you
  are not facing these issues, the default verbose output includes a lot of
  tool results, which can quickly overflow your terminal scrollback limit
  (which helps perf), cutting off the beginning of the session.
  In a Neovim buffer it's just `gg` (reliably beginning of session), `G`
  (latest message/enter tail mode), `<C-u>` / `<C-d>` (page up/down), search,
  marks, yank (with no copy formatting issues caused by trailing whitespace).
- **Rendering flicker and redraw jitter.** Streaming tokens in the TUI repaint
  the whole screen; inside tmux this spirals into thousands of scroll
  events per second ([#9935](https://github.com/anthropics/claude-code/issues/9935),
  [#3648](https://github.com/anthropics/claude-code/issues/3648)). cc.nvim
  appends to a buffer — no alt-screen, no repaint storms.
- **Long sessions get sluggish.** The TUI holds and redraws the entire
  conversation from the top on every update. A buffer doesn't care how
  long the session is, and `history_max_records` caps resume rendering.
- **Freezes and hangs.** `/plan` freezing the UI
  ([#22032](https://github.com/anthropics/claude-code/issues/22032)) or
  the renderer deadlocking with no input accepted
  ([#25286](https://github.com/anthropics/claude-code/issues/25286)) —
  the only fix is killing the process from another terminal. cc.nvim
  runs `claude` as an async subprocess, so a stuck CLI never locks your
  editor, and `:CcStop` sends a proper `control_request` interrupt.
- **Tmux hostility.** Mouse-event capture breaks tmux copy/scroll
  ([#38810](https://github.com/anthropics/claude-code/issues/38810)); SSH
  and embedded terminals corrupt
  ([#13504](https://github.com/anthropics/claude-code/issues/13504),
  [#15875](https://github.com/anthropics/claude-code/issues/15875)). No
  mouse capture here — tmux copy mode just works.
- **Pasted text is collapsed to `[Pasted text +12 lines]`.** Painful to
  review or revise, especially when you're dictating with speech-to-text
  and need to scan what actually landed. The prompt buffer shows the
  full text, always.
- **Cramped input box.** The prompt is just a Neovim window — resize it
  to whatever height suits you, and use every vim motion, plugin, autocomplete,
  and keybinding you've already configured and are accustomed to.
- **Verbose tool output overflows everything.** Tool results are folded
  by default so session output stays scannable; when you do expand
  something, a configurable `max_tool_result_lines` caps how much renders.
  `:CcFold 0..4` toggles global disclosure levels. Foldlevel 1 folds each
  turn's tool calls and working notes into one line, leaving the final
  answer, so a session reads as User, Agent, User, Agent. Then open folds
  to dig in.

On top of avoiding the pain points above, cc.nvim uses the `claude/codex` CLI
directly (zero extra dependencies beyond what you already have), so all
Claude Code/Codex features — commands, skills, hooks, MCP servers, your team
subscription auth, etc. — work out-of-the-box unmodified.

## Make it yours

In neovim tradition, cc.nvim is designed to be tailored.
Nearly every visible element is configurable:

- **Statusline.** Pass `statusline.format = function(state)
  ... end` and render whatever you want using standard Neovim statusline
  syntax. The `state` table hands you `is_thinking`, `spinner_frame`,
  `interrupt_pending`, `total_tokens`, `input_tokens`, `output_tokens`,
  `cost_usd`, `mode`, `branch`, `pr`, `model`, `cli_version`,
  `session_name`, `session_id`, `remote_control`, `remote_control_state`,
  `awaiting_permission`, and `window_width` — build
  your own layout around any subset.
- **Per-tool input rendering.** `tool_input_format = function(tool_name,
  input) -> string | nil` lets you decide exactly how each tool's input
  is displayed below its header (custom Bash prefixes, compact Edit
  previews, summaries for your favorite MCP tool). Return `nil` for the
  built-in default.
- **Per-tool icons.** Every tool gets a glyph (nerdfont auto-detected,
  unicode fallback). Swap any of them: `tool_icons.icons = { Read = '📖',
  Bash = '$', MyMcpTool = '🔧' }`. Set a `default` for unknown tools.
  `ToolGroup` is the icon on the header folding a turn's tool calls.
- **Full highlight control.** `CcUser`, `CcAgent`, `CcTool`, `CcToolInput`,
  `CcOutput`, `CcError`, `CcCost`, `CcDiffAdd/Delete/Hunk`, `CcCaret`,
  `CcStl*`, and more — all link to existing colorscheme groups by default,
  so your theme drives them. Override any with `vim.api.nvim_set_hl`.
- **Layout knobs.** `layout = 'horizontal' | 'vertical'`, `prompt_height`,
  per-window `line_numbers` and `wrap`, output `cursorline`,
  `default_fold_level`, `max_tool_result_lines`, custom `foldtext` function.

See [Configuration](#configuration) and [Highlights](#highlights) for the
full list.

## Requirements

- Neovim **0.10+** (required for inline `virt_text` carets)
- `claude` or `codex` CLI in `$PATH`
- Optional: [nvim-cmp](https://github.com/hrsh7th/nvim-cmp) for richer slash
  command completion (an omnifunc fallback ships for users without it)

Verify with `:checkhealth cc` after installation.

## Installation

### Local directory (packer.nvim)

```lua
use {
  '/Users/you/src/cc.nvim',
  config = function() require('cc').setup() end,
}
```

### Manual / lazy load

```lua
vim.opt.runtimepath:prepend(vim.fn.expand('~/src/cc.nvim'))
require('cc').setup()
```

## Quick start

```vim
:CcNew
:CcNew opus high remote
```

This opens a horizontal split: output buffer on top, editable markdown prompt
on the bottom. Type your message, then press `<CR>` in normal mode (or run
`:CcSend`) to submit. The response streams into the output buffer. Optional
`:CcNew [model] [effort] [remote[=name]]` arguments override the configured
provider defaults for that session only. Recognized model families also select the provider:
`gpt-*`, `o3*`, `o4*`, `codex-*`, and `openai/*` use Codex; `claude-*`,
`opus`, `sonnet`, `haiku`, and `fable` use Claude. Unknown model names use
the configured provider.

Model names come from the CLIs themselves: run `:CcModelsUpdate` to fetch
the current catalogs from `claude` and `codex` into a local cache, which
then drives `:CcNew` / `:CcModel` completion and shorthand resolution. Run
it again whenever new models are released. Model arguments support
shorthand and conservative fuzzy matching — for example, `sol`, `soll`,
and `gpt56sol` all resolve to the cached `gpt-*-sol` model. Configured
models take precedence over cached ones, so stable shorthand follows
future model upgrades. Ambiguous input is rejected with matching choices
instead of being guessed.

## Commands

| Command | Description |
|---|---|
| `:CcNew [model] [effort] [remote[=name]]` | Open cc.nvim, optionally overriding the model and reasoning effort and enabling Remote Control for this session |
| `:CcClose` | Close cc.nvim (kill process, close windows) |
| `:CcToggle` | Toggle visibility |
| `:CcClear` | Start a fresh session in the current windows |
| `:CcSend` | Submit the prompt buffer to the agent |
| `:CcStop` | Interrupt current turn (stream-json `control_request`) |
| `:CcFold {n}` | Set output fold level (0..4) |
| `:CcPlan` | Open in plan mode (`--permission-mode plan`) |
| `:CcPermissionMode [mode]` | Set permission mode (no arg = picker with one-line descriptions; tab-completes the six modes). Sent live to an active session via `set_permission_mode` control_request, else stored for the next `:Cc` / `:CcNew`. |
| `:CcRemote [name]` | Toggle Claude Remote Control live, or for the next `:CcNew`; optional name renames the session (shown in claude.ai too) |
| `:CcPlanShow` | Open the most recent plan file |
| `:CcResume [id\|claude\|codex] [remote[=name]]` | Resume by ID, or open the all-provider picker (optionally filtered by provider); `remote` enables Remote Control on the resumed session |
| `:CcContinue` | Resume the most recent session for the current cwd across providers |
| `:CcHistory` / `:CcHistory!` | Pick a session across providers (! = all projects) |
| `:CcRename [name]` | Rename the current session (no arg = show current title) |
| `:CcEffort [level]` | Set reasoning effort on the active session; without a session, set the in-memory default for the next `:CcNew` |
| `:CcModel [model]` | Set the active session's model for subsequent turns; no argument reports the current model |
| `:CcModelsUpdate [provider]` | Fetch the available models from the `claude` and `codex` CLIs (or just one) and refresh model completion |
| `:CcJumpToLastMessage` | Move the output cursor to the start of the latest turn's last agent message and scroll it to the top (see [Jump to the last message](#jump-to-the-last-message)) |
| `:CcJumpToNextMessage` / `:CcJumpToPrevMessage` | Step the output cursor to the next or previous turn's last agent message (see [Jump to the last message](#jump-to-the-last-message)) |
| `:CcPeek` | Tail a running Bash tool call in a floating window (see [Peeking at running Bash](#peeking-at-running-bash)) |
| `:CcPeekInstall` / `:CcPeekUninstall` | Install / remove the `PreToolUse` hook that wires up `:CcPeek` |
| `:CcDumpNdjson [path]` | Tee raw NDJSON from the subprocess to a file (no arg = stop) |

## Default keymaps

**Prompt buffer (normal mode):**

| Key | Action |
|---|---|
| `<CR>` | Submit prompt |
| `<C-c>` | Interrupt generation |
| `<C-l>` | Clear prompt buffer |
| `go` | Jump to output buffer |
| `<S-Tab>` | Cycle permission mode (`default → acceptEdits → plan → default`) — also bound in insert mode |

**Output buffer:**

| Key | Action |
|---|---|
| `za` / `zo` / `zc` | Standard fold toggles |
| `zM` / `zR` | Collapse / expand all folds |
| `gp` | Jump to prompt buffer |
| `<S-Tab>` | Cycle permission mode |

## Configuration

```lua
require('cc').setup({
  auto_rename = {
    enabled = true,
    placeholder = 'auto-generating-name...', -- false/'' disables
    prompt = 'Generate a very short, descriptive kebab-case name (2-5 hyphenated lowercase words) for this user prompt. Return only the name — no commentary, no quotes, no trailing punctuation.\n\nPrompt: ${prompt}',
    timeout_ms = 30000,
    validate = nil,
  },

  cursorline = {
    output = false, -- true highlights the cursor's screen row only
  },

  default_fold_level = 2,
  foldtext = nil,

  highlights = {
    fold = nil,
  },

  history_max_records = 500,

  keymaps = {
    clear_prompt = '<C-l>',
    cycle_permission_mode = '<S-Tab>',
    goto_output = 'go',
    goto_prompt = 'gp',
    interrupt = '<C-c>',
    submit = '<CR>',
    submit_keypad = '<kEnter>',
  },

  layout = 'horizontal',

  limits_log = nil,

  line_numbers = {
    output = false,
    prompt = false,
  },

  markdown_highlight = {
    agent = true,
    user = true,
  },

  max_tool_result_lines = 50,
  -- Models cache written by :CcModelsUpdate; drives model completion.
  models_path = nil, -- nil → stdpath('data') .. '/cc/models.json'
  -- Called when a Claude or Codex tool permission prompt opens.
  on_permission_prompt = nil, -- function(event)
  permission_timeouts = {}, -- { { after = seconds, callback = function(event) end }, ... }
  on_permission_resolved = nil, -- function(event)
  permission_denials = { -- auto-mode classifier blocks; see Permission prompts
    enabled = true,
    label = 'Blocked by auto mode',
    approve_prompt = '...', -- ${tool_name} ${input} ${reason} ${where}
  },
  advisor = { -- advisor tool header and fold labels; see Advisor
    running = 'reviewing the conversation',
    reviewed = 'reviewed',
    redacted = 'reviewed (guidance encrypted)',
    declined = 'declined to advise on this request',
    unavailable = 'unavailable (${error_code})',
    guidance_label = 'Guidance:',
    reason_label = 'Reason:',
  },
  peer_message_hold = { -- cross-session messages the CLI held; see Held messages
    enabled = true,
    held_format = '...', -- ${from} ${cause}
    dropped_format = '...', -- ${from} ${outcome}
  },
  -- One-line summaries shown in the :CcPermissionMode picker, keyed by mode.
  permission_mode_descriptions = { --[[ see lua/cc/config.lua for defaults ]] },
  prompt_height = 10,
  prompt_max_height = 30,
  prompt_placeholder = 'Write prompt here. Press <Enter> in normal mode to submit.',
  provider = 'claude', -- 'claude' | 'codex'

  providers = {
    claude = {
      auto_rename_model = 'haiku', -- one-shot session-title model; nil → CLI default
      -- Bare names also resolve Bash login aliases (for example,
      -- alias cc='claude --chrome').
      cmd = 'claude',
      effort = 'medium',
      extra_args = {},
      forward_subagent_text = true, -- --forward-subagent-text; false for CLIs that reject it
      model = nil, -- nil → the CLI's default model
      permission_mode = nil,
    },
    codex = {
      approval_policy = nil,
      auto_rename_model = nil, -- one-shot session-title model; nil → CLI default
      cmd = 'codex',
      effort = 'medium',
      extra_args = {},
      model = nil, -- nil → the CLI's default model
      sandbox = nil,
    },
  },

  remote_control = {
    stderr_notice = true, -- route CLI stderr lines to the output buffer; false uses WARN popups
    stderr_notice_format = 'claude: %s', -- stderr line, prefix intact
    notice_format = 'Remote Control: %s', -- session_url
    disabled_notice = 'Remote Control disabled',
    resync_notice = 'Remote Control: re-creating the claude.ai session so history syncs',
    error_format = 'Remote Control failed: %s', -- CLI error text for a refused request
    failed_format = 'Remote Control failed: %s (:CcRemote to retry)', -- bridge_state failed/policy_disabled
    interrupted_notice = 'Interrupted remotely', -- turn aborted from claude.ai
    rename_error_format = 'Rename failed: %s', -- rename_session control error
    resume = 'off', -- 'auto' re-enables on :CcResume when the session exited with it on
  },

  resume_guard = {
    enabled = true, -- ask before resuming a Claude session another process holds
    picker_marker = '●', -- marks those sessions in :CcHistory; '' hides it
  },

  show_thinking = true,
  show_turn_cost = true,
  splash = true,
  jump_to_last_message_on_turn_end = true, -- see "Jump to the last message"

  streaming = {
    -- Coalesce text/thinking deltas into one output-buffer update per frame.
    -- Valid range: 10–1000ms.
    render_interval_ms = 33,

    -- Maximum live Markdown refresh rate. Valid positive range: 0.5–60Hz.
    -- Any negative value disables live refreshes and highlights once when
    -- the current text/thinking block completes.
    markdown_hz = 5,
  },

  statusline = {
    context_window = nil,
    enabled = true,
    format = nil,
    -- Highest priority first; lower-priority components disappear as the
    -- output window narrows. Applies only to the default formatter.
    priorities = {
      'tokens',
      'model',
      'effort',
      'activity',
      'mode',
      'git',
      'session_name',
      'remote_control',
    },
    model_icons = {
      -- Nerd Font: Claude ✻ / Codex ; Unicode: Claude ⁕ / Codex ›
      claude = nil, -- string override; '' hides the icon
      codex = nil,
      use_nerdfont = nil,
    },
    remote_control_labels = { connected = 'remote', reconnecting = 'remote…' },
    spinner = {
      frames = nil,
      frames_nerdfont = {
        '\xef\x89\x94',
        '\xef\x89\x91',
        '\xef\x89\x92',
        '\xef\x89\x93',
      },
      frames_unicode = { '⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏' },
      interval_ms = 500,
      use_nerdfont = nil,
    },
    tokens_icon = 'τ',
  },

  tool_group_format = nil, -- function(count) -> string; nil → 'Work: N tool calls'

  tool_icons = {
    default = nil,
    icons = {},
    use_nerdfont = nil,
  },

  tool_input_format = nil,
  turn_cost_format = nil,

  wrap = {
    output = true,
    prompt = true,
  },
})
```

Set `limits_log = '~/cc-limits.jsonl'` to append rate-limit readings from both
providers, with one JSON row per window containing `ts`, `provider`, `window`,
`used_pct`, `resets_at`, `status`, and `plan` when available.
Logging defaults to off (`nil`, `false`, or `''`); unchanged usage, reset time,
and status are deduplicated per provider and window.

Invalid streaming values are ignored with a warning and fall back to the
defaults shown above. Delta rendering and Markdown highlighting are throttled
independently: text remains responsive at the render interval even when
Markdown is configured to refresh less often or only at block completion.

### Jump to the last message

While a turn streams, the output window tails the newest line. When the turn
ends, the cursor moves to the first line of its last agent message (the text
after its final tool call) and that line scrolls to the top of the window, so
you can read the answer from its start. This only happens if the window was
tailing (cursor on the last line); a view you have scrolled away is left
alone. If the line sits inside a closed fold, the cursor lands on the fold. A
turn with no text after its last tool call, such as one interrupted before
replying, does not move anything.

Because the cursor is no longer on the last line, tailing stops there: later
output, including new turns, does not scroll the window until you move back
to the last line (`G`). The jump also applies to an output window in another
split or tab. If the output is hidden and was tailing when you left it, the
jump becomes its saved view, so it reopens on the message. Sending a prompt,
typed or through `cc.send_prompt`, puts the output back on its tail, hidden
or not, so that turn's reply gets the jump too.

`:CcJumpToLastMessage` makes the same jump on demand, from any position and
whether or not the option is on. It targets the most recent turn that has a
last message. Set `jump_to_last_message_on_turn_end = false` to keep tailing
through turn ends.

`:CcJumpToNextMessage` and `:CcJumpToPrevMessage` step through every turn's
last message, including turns replayed by `:CcResume`. Next goes to the
nearest one below the cursor line, prev to the nearest one above, and both
land the same way. From inside a closed fold they search from the fold's end
or start, so a fold never traps the cursor. With nothing further in that
direction, the cursor stays put and a short notice says so. Like
`:CcJumpToLastMessage`, they work from the prompt buffer too.

## Progressive disclosure

The output buffer is foldable with five logical levels:

| `foldlevel` | Turn with several tool calls | Turn with one tool call |
|---|---|---|
| 0 | Only User / Agent turn headers | same |
| 1 | + final agent text, tool calls folded to one `Work: N tool calls` line | + agent text, the tool's one-line summary |
| 2 *(default)* | + tool summary lines and the text between calls | + tool input |
| 3 | + tool inputs (Bash commands, Edit diffs) | + tool result |
| 4 | + tool results (stdout, read file contents) | same |

An agent turn with two or more tool calls gets one group. It runs from the
start of the turn through its last call, so the text and thinking between
calls fold away with them; only the text after the last call, usually the
summary, stays outside. While a turn streams, text after the latest call
shows at turn level until the next call pulls it into the group. Empty
`∴ Thinking...` lines are left out of groups. A turn with a single tool call
has no group and looks as it always did; a second call groups the turn.
The group is one more branch in the tree, so a lone tool sits one level
shallower than grouped ones and opens one `:CcFold` level earlier: collapsed
at 1, input open at 2, output open at 3. Every fold opens with one `zo`. The
header's count updates as calls stream in, and while a call is running the
folded header also shows it with its timer, the way a folded subagent
`Activity:` header does.

Every foldable header gets a caret prefix rendered as inline `virt_text`:
`▾` when open, `▸` when folded. Carets stay in sync with Vim's fold state
automatically. Tool headers use per-tool icons (nerdfont or unicode glyphs,
auto-detected) instead of a plain `Tool:` prefix.

Example at `foldlevel=1`:

```
▾ User:
  Fix the bug in auth.ts where tokens expire too early

▾ Agent:
  ▸ ⚒ Work: 3 tool calls

  Fixed. The expiry was '1h'; changed to '24h'.
  ── $0.05 │ 12k in │ 55 out ──
```

The same turn at `foldlevel=2`:

```
▾ Agent:
  ▾ ⚒ Work: 3 tool calls
    I'll look into the token expiration.

    ▸ ▤ Read: src/auth.ts

    ▸ ✎ Edit: src/auth.ts

    Now the tests.

    ▸ ❯ Bash: npm test

  Fixed. The expiry was '1h'; changed to '24h'.
```

Unfold a group or tool with `zo`, or change globally with `:CcFold 1` and
the standard `zM` / `zR`.

### Subagent activity

When Claude delegates to a subagent, everything the subagent does streams
into an `Activity:` section nested inside the `Subagent:` tool block. The
section folds one level below its `Subagent:` header (level 3 for a lone
call, 4 inside a Work group), so at the default `foldlevel=2` it stays closed
and its header shows the subagent's most recent step: the running tool with
its live timer, or the first line of its latest message. Open it (`zo`, or
`:CcFold 3` / `:CcFold 4`) to see each nested tool call with its input and result, plus
the subagent's text and thinking, laid out like top-level tools two depths
deeper. Fold state is never changed behind your back: sections open or close
only via `:CcFold` or your own `zo` / `zc`.

```
▾ Agent:
  Let me analyze the codebase.

  ▾ 󰋘 Subagent: Explore codebase structure 󰔛 42s
      prompt: List all source files
    ▸ Activity: 󰈙 Read: lua/cc/output.lua 󰔛 2s
```

Subagent tool calls always stream; text and thinking need the
`--forward-subagent-text` CLI flag, which `providers.claude.forward_subagent_text`
(default `true`) passes for you. Codex works the same way: a spawned agent's
thread renders as a `Subagent: /root/<name>` block whose Activity section
fills from that thread's items, and its final message becomes the block's
output.

## Interactive features

Claude Code's interactive tools get specialized UI:

- **Plan mode** (`:CcPlan`) — pass `--permission-mode plan` so edits are
  blocked until a plan is written. When the agent calls `ExitPlanMode`, a
  centered float previews the plan and `vim.ui.select` offers
  Approve / Reject (with optional reason) / Edit Plan.
- **AskUserQuestion** — opens `vim.ui.select` for single-choice, or a
  multi-step picker for `multiSelect: true` questions. Free-text "Other"
  always available.
- **MCP elicitation** — URL requests open in your browser via `vim.ui.open`;
  form requests prompt each schema field via `vim.ui.input`.
- **Permission prompts** — any other restricted tool opens a floating
  window showing the full tool input (Bash command, Edit diff, MCP YAML,
  …) highlighted with the matching filetype, with `a` / `A` / `d` /
  `q` for Allow / Always Allow (session) / Deny / Cancel. See
  [Permission prompts](#permission-prompts-1) below.

### Permission prompts

<img src="assets/permission-prompt.png" alt="cc.nvim permission prompt" width="800">

When the CLI requests permission for a tool call, cc.nvim opens a
centered floating window instead of a one-line `vim.ui.select`. The
title row shows the tool name plus a short description/summary
(highlighted with `CcPermission`); the body shows the full input with
an appropriate `filetype` so syntax highlighting kicks in (`bash` for
Bash, `diff` for Edit/MultiEdit/Write, plain for everything else); the
footer lists the available keys.

Set `on_permission_prompt` to receive an event when this window opens,
for example to send a desktop notification. The event contains `provider`,
`session_id`, `session_name`, `prompt_bufnr`, `output_bufnr`,
`output_bufname` (the basename shown by buffer-list integrations),
`tool_name`, `input`, and `kind` (`permission`, or `denial` for an
auto-mode block; see below). Tool approval events also include `request_id`,
`opened_at` (epoch seconds), `elapsed` (seconds since opening), and these handles:

- `event.resolve('allow'|'deny', message)` answers and dismisses the prompt,
  returning `true` once, then `false` on further calls. Allow always means
  **allow once**, never a persistent rule. A denial message replaces
  `User denied via cc.nvim` in Claude's control response.
- `event.enable_remote()` enables Remote Control for this instance using its
  current session name. Returns `true` if it sent an enable, `false` if the
  bridge is ready/connected/reconnecting, an enable is already in flight,
  the prompt has resolved, or the provider does not support Remote Control.
- `event.disable_remote()` disables Remote Control for the instance, including
  from the resolved callback. Returns whether a request was sent.

`permission_float = 'visible'` stops a float from opening over whatever you
are doing. It opens on its own only when the current window shows that
instance's output or prompt. Otherwise the request waits: the instance shows
as waiting, `on_permission_prompt` fires, and the timeout stages run. The
float opens when you enter the instance or call `focus_instance`. The
default, `'always'`, opens it as soon as the request arrives.

`permission_timeouts` is an ordered list of `{ after = seconds, callback = function(event) }`.
Each delay starts when the preceding stage fires; the first starts when the
prompt opens. Fractional seconds are supported. Stage events add a 1-based
`stage`; opening and resolved events have no stage. Only pending requests run
stages, and resolution or instance teardown stops and closes their timers.

`on_permission_resolved(event)` runs once for every resolved tool approval.
It adds `behavior` (`allow` or `deny`), `source` (`local` for float choices,
`remote` for bridge answers, `api` for either resolve API, or `closed` for
process exit/instance teardown), `variant` (the choice, such as
`allow_once`, `allow_always`, `deny`, `approve` or `dismiss`), and
`remote_enabled_by_stage` (boolean).
Remote cancellation does not contain the actual decision, so `behavior` is
nil when it is unknown; an echoed remote response supplies it when available.
Teardown reports `deny` without sending an answer to the exiting process.

For example, give yourself two minutes to answer locally, then forward the
pending Claude prompt to the phone app through Remote Control. After another
15 minutes, deny with guidance for the model. Reset Remote Control after
resolution only if a stage enabled it:

```lua
require('cc').setup({
  permission_timeouts = {
    { after = 120, callback = function(event)
      event.enable_remote()
    end },
    { after = 900, callback = function(event)
      event.resolve('deny', 'Approval timeout. Attempt to work around safely, else continue other work and report this denial.')
    end },
  },
  on_permission_resolved = function(event)
    if event.remote_enabled_by_stage then event.disable_remote() end
  end,
})
```

The default empty stages and nil resolved callback add no automatic action.
Callback errors are reported without breaking the prompt or later stages.
These options apply to the tool approval float, including Codex command/file
approvals. Codex supports allow/deny decisions but its approval protocol has
no custom denial message or Remote Control. Specialized plan-mode, question,
and elicitation dialogs retain their own handling.

| Key | Action |
|---|---|
| `a` | Allow once |
| `A` | Always Allow for this session |
| `d` | Deny |
| `q` / `<Esc>` | Later: hide the float, keep the request pending |

Nothing but `a`, `A` and `d` answers. Moving focus off the float (`<C-w>w`,
a click, a command that switches windows) or wiping its buffer only hides
it, so a prompt you never saw can't read as your denial. A hidden request
stays pending, with its timeout stages running. Entering that instance's
output or prompt buffer reopens it, unless you put it off with `q`/`<Esc>`;
`require('cc').focus_instance()` reopens it either way.

`A` persists by echoing the CLI's `permission_suggestions` (precise
input-shape rules — e.g. a specific Bash command prefix) when the CLI
sends them, falling back to a coarse tool-name rule otherwise. The
rules are sent back via `updatedPermissions` in the `can_use_tool`
control response and live for the rest of the session.

#### Deferring an unanswered prompt

A timeout stage can defer a Claude tool prompt instead of denying it:

```lua
{ after = 900, callback = function(event)
    if not event.defer() then event.resolve('deny', 'Approval timeout') end
end }
```

`event.defer(message)` answers the CLI at once with a deny carrying
`message` (default `permission_deferrals.message`: "Deferred, not denied:
…"), so the agent moves on. The request stays queued:
`list_instances()` reports it with `deferred = true`, and it no longer counts
as waiting. The output shows `⏸ Deferred (queued for you)`.

Answer it later with `require('cc').resolve_permission(request_id, ...)`.
cc.nvim sends the agent `permission_deferrals.approved_prompt` or
`denied_prompt` as a message, now or when its turn ends. An approval also
arms a one-time allow: the agent's next permission request for exactly that
call (Bash by command) is answered allow with no prompt, once, within
`preapproval_ttl` seconds. If the agent retries before you answer, the live
prompt replaces the deferred entry. Teardown drops deferred entries and
unused allows. `defer` returns `false` for denial floats, Codex, and a
request already answered.

#### Auto-mode denials

In auto mode the CLI denies a call outright when its classifier blocks it,
and only falls back to a real prompt after repeated denials. cc.nvim treats
each block (`system/permission_denied` with `decision_reason_type =
"classifier"`) like a permission prompt: the instance shows as waiting, the
output gets a `⛔ Blocked by auto mode` card with the tool, an input summary,
and the classifier's reason, and the same float opens with `a` Approve and
`d` Dismiss (`q` / `<Esc>` hide it for later). Other denial kinds (rules, `dontAsk`) are ignored.
Blocks inside a subagent surface on the parent session.

The same `on_permission_prompt`, `permission_timeouts`, and
`on_permission_resolved` callbacks run. Their events carry `kind = 'denial'`,
`reason`, `tool_use_id`, and `agent_id` (subagent blocks), so a notification
can say "blocked by auto mode". There is no CLI request to answer, so:

- Approve (or `event.resolve('allow')`) submits `permission_denials.approve_prompt`,
  a user message authorizing that exact tool and input so the classifier sees
  your intent on retry. Mid-turn, it is held and submitted when the turn ends.
- Dismiss, `event.resolve('deny', ...)` (e.g. a timeout stage), and teardown
  clear the waiting state and send nothing.
- `event.enable_remote()` still enables Remote Control, but it does not reach
  your phone: Claude's mobile push fires only while a prompt or question is
  pending in the CLI, and a denial leaves nothing pending.

To get a real prompt instead, route the retry through hooks: a
`PermissionDenied` hook returns `{"hookSpecificOutput":
{"hookEventName":"PermissionDenied","retry":true}}`, and a `PreToolUse` hook
answers `"ask"` when the model retries that call. The retry then arrives as a
normal permission prompt, which Remote Control does push. When a prompt
arrives for the same tool and input as an open denial float (Bash compared
by command, other tools by input without `description`), the float closes
with `source = 'superseded'` and a notice
(`permission_denials.superseded_notice`), so one block yields one prompt.

Every `system/permission_denied`, of any decision type (classifier, deny
rule, ...), fires `User CcPermissionDenied` with `data = { bufnr,
prompt_bufnr, session_id, session_name, cwd, tool_name, tool_use_id, input,
decision_reason_type, reason, message, agent_id }`, for logging blocks that
open no prompt. A `PreToolUse` hook's deny never reaches the stream; the hook
has to report it itself.

#### Timed-out prompts

A resolve from inside a timeout stage callback is a timeout:
`on_permission_resolved` gets `timed_out = true`. When that resolve denies a
real prompt (not a denial float, which sends nothing), the agent is left
waiting on you, so the instance stays `waiting` after its turn ends, with the
prompt in `list_instances()[i].blocked` (`{ kind, toolName, input, at }`).
The next user turn, typed or sent through Remote Control, clears it.

#### Untrusted workspace

A session started where the trust dialog was never accepted ignores the
repo's `.claude/settings.json` (allow rules, hooks, plugins). The CLI reports
this only on stderr (`Ignoring 1 permissions.allow entry from
.claude/settings.json: this workspace has not been trusted. ...`). cc.nvim
renders it as a notice with a one-step fix (`cd <root> && claude`, then
accept the dialog and restart the session), records
`list_instances()[i].untrusted = { root, fix }`, and fires `User
CcUntrustedWorkspace` once per process with `data = { bufnr, prompt_bufnr,
cwd, root, fix, line, session_name }`. `root` is the path the CLI names in
`projects["..."]`. cc.nvim never writes trust itself. `require('cc').enable_remote(ev.data.bufnr)`
turns Remote Control on for that session from the handler, so a later push
can reach your phone.
`untrusted_workspace.enabled = false` turns this off (the line is then a
plain stderr notice). A git worktree inherits its main checkout's trust
(Claude Code 2.1.310).

### Advisor

Calls to Claude Code's [advisor tool](https://code.claude.com/docs/en/advisor)
render as tool blocks named `Advisor`. The header reads `reviewing the
conversation` while the advisor works, then shows the outcome: `reviewed`,
`declined to advise on this request`, or `unavailable (<error_code>)`.
Readable guidance or a decline reason sits in a `Guidance:` / `Reason:` fold
under the header. Guidance the API returns encrypted
(`advisor_redacted_result`) is readable only by Claude, so the header says
`reviewed (guidance encrypted)` and nothing is shown. Strings live under `advisor` in the config.

### Held messages

The CLI holds a cross-session message (`SendMessage` from another session)
instead of delivering it when the sender runs in a different permission
class: `bypass` (`bypassPermissions`) or `prompting` (every other mode). The
terminal UI asks you to approve it; the CLI offers no approval to an SDK host,
so in cc.nvim a held message expires undelivered after a few minutes unless
the two modes come to match. cc.nvim handles the CLI's
`system/peer_message_hold` events: a hold or drop renders a notice in the
output buffer and a WARN notification (`peer_message_hold.enabled = false`
silences both), and `list_instances()` lists it in `peerHolds`. A message the
CLI later releases leaves the list.

To avoid holds, run both sessions in the same mode: `cc.open({ permission_mode
= ... })` passes `--permission-mode` for that session only.

### Permission mode

cc.nvim tracks the CLI's current permission mode (`default`,
`acceptEdits`, `plan`, `bypassPermissions`, `auto`, `dontAsk`) in the
statusline. Change it mid-session:

- `<S-Tab>` in either buffer cycles `default → acceptEdits → plan → default`
- `:CcPermissionMode` opens a picker; `:CcPermissionMode <mode>` jumps
  straight to a mode (tab-completes)

What each mode does (the picker shows these; override the wording via
`permission_mode_descriptions`):

| Mode | Behavior |
|---|---|
| `default` | Ask before anything not covered by allow rules |
| `acceptEdits` | Auto-approve edits in cwd and basic file commands (mkdir, touch, rm, mv, cp, sed); ask for the rest |
| `plan` | Read-only until you approve a plan |
| `auto` | An AI classifier approves or denies each call; prompts only when it can't decide |
| `dontAsk` | Never prompts; anything that would have asked is denied instead |
| `bypassPermissions` | Never prompts; everything runs. Deny rules, explicit `ask` rules, and safety checks on paths like `.git/` and `.claude/` still apply |

To run long tasks without prompts, use `bypassPermissions`. `dontAsk`
also never prompts, but it fails the call instead of running it.

Live sessions get a `set_permission_mode` control_request on stdin so
the CLI switches without restart. If no session is running, the choice
is stashed for the next `:Cc` / `:CcNew`. Mode changes the CLI initiates
(Shift+Tab round-trip from inside the CLI, `ExitPlanMode`, etc.) flow
back through `system`/`status` messages so the statusline stays in sync.

The CLI can refuse a live switch: `bypassPermissions` is only accepted
when the session was launched with `--permission-mode bypassPermissions`
or `--dangerously-skip-permissions`, and settings can disable it
entirely; `auto` can be unavailable. When that happens cc.nvim shows the
CLI's reason as a notice in the transcript and a warning, and the mode
stays unchanged. Set `providers.claude.permission_mode = 'bypassPermissions'`
(or `:CcPermissionMode bypassPermissions` with no session running) so
the next session launches with it instead.

### Usage limits and API errors

When a turn fails at the API instead of streaming a response, the CLI
sends a synthetic assistant message tagged with an `error` (rate limit,
authentication, billing, output-token cap). cc.nvim renders its text as
an `── Error: … ──` notice in the transcript and raises a warning, so a
limit-hit turn never ends in a bare cost line. `rate_limit_event`
messages render too: `Approaching usage limit (5-hour) · 90% used`,
`Usage limit reached (5-hour) · resets 15:00`, and `Usage limit lifted`
once the window resets. Error `result`s (`error_during_execution`,
`error_max_turns`, …) get the same treatment. These lines use `CcError`.

## Remote Control

Drive a Claude session from your phone via claude.ai/code. Enable at startup
with `:CcNew opus high remote` or `:CcNew opus high remote=phone`; the
`remote[=name]` keyword can go anywhere among the arguments. Toggle a live
bridge with `:CcRemote [name]`. Without a live session, `:CcRemote` toggles
Remote Control for the next `:CcNew`.

The claude.ai session URL is printed as a notice in the output buffer. The
statusline shows `remote` while connected and `remote…` while reconnecting.
Requires the Claude CLI to be logged in to claude.ai.

The cc.nvim session name is the claude.ai title. `remote=<name>` renames the
session the same way `/rename <name>` does, and `:CcRemote` on a session
that already has a name hands that name to the bridge. Without a name the
bridge comes up under the CLI's `<hostname>-<two-word-slug>` and follows
whatever cc.nvim names the session later, whether from auto-rename or
`/rename`, via the CLI's `rename_session` control request. If that request
fails the output shows `remote_control.rename_error_format`.

Remote Control is off after `:CcResume` unless you ask for it. Pass
`remote[=name]` to `:CcResume` (with an id, a provider filter, or on its own
before the picker) to enable it for that session, or set
`remote_control.resume = 'auto'` to re-enable it whenever the resumed
transcript shows the session exited with Remote Control on.

When a resumed session's transcript still names a claude.ai session, the
CLI reattaches to it on enable: same URL, phone history intact. The CLI
skips its history flush on reattach, so turns made while Remote Control was
off would never reach the phone
([claude-code#95437](https://github.com/anthropics/claude-code/issues/95437)).
cc.nvim checks the transcript for turns recorded after the last bridge
binding; if there are any, it cycles the bridge off and on once instead,
which creates a fresh claude.ai session with the full history and prints
`remote_control.resync_notice`.

Prompts sent from the phone appear in the output buffer as user turns.
cc.nvim launches the CLI with `--replay-user-messages` and drops the echoes
of its own prompts.

Permission prompts can be answered from either side: answering in cc.nvim
dismisses the prompt on the phone; answering on the phone closes cc.nvim's
floating prompt and marks the tool `Answered remotely` in the transcript.
The same applies to the plan-mode, AskUserQuestion, and MCP elicitation
dialogs, which now use cc.nvim's own floating picker instead of
`vim.ui.select` so a remote answer can close them at any step.

Stopping a turn from the phone renders `remote_control.interrupted_notice`
with the turn's timing and no cost line, the same as a local interrupt. A
permission-mode change from the phone shows in the statusline immediately.
A model change from the phone shows up only when the next turn starts; the
CLI emits nothing on stdout at switch time.

`bridge_state` can end in `failed` or `policy_disabled`. Both are terminal:
the output shows `remote_control.failed_format` with the CLI's detail, the
statusline label clears, and `:CcRemote` enables again in one step.
`reconnecting` recovers on its own and shows as `remote…`. Disabling Remote
Control mid-turn leaves the running tool and any open permission prompt
untouched.

The CLI writes informational lines to stderr with a `[bridge]` prefix, for
example `[bridge] no session-anchored default-branch evidence` when the repo
has no `refs/remotes/origin/HEAD`. cc.nvim renders these, and every other
stderr line, as notices in the output buffer rather than popups, since a
popup wider than the command line stops Neovim at a hit-enter prompt
(`remote_control.stderr_notice = false` restores the popups). That
particular one is harmless for local work; `git remote set-head origin -a`
in the repo silences it.

## Peeking at running Bash

Long-running Bash tool calls (`yarn install`, builds, test runs) only show
their output once they finish. `:CcPeek` opens a floating window that
live-tails the call's stdout/stderr while it runs.

The mechanism is a `PreToolUse` hook (`hooks/cc-peek-wrap.sh`) that wraps
Bash commands with timeout ≥ 30s in `tee
$XDG_CACHE_HOME/cc-peek/<session>/<id>.log` (or `~/.cache/cc-peek/...`),
preserving the original exit code via `set -o pipefail`. `:CcPeek` reads
the running `tool_calls` from the current session, tails that log file,
and pins a footer to the buffer when the tool finishes.

Setup is opt-in (the hook is not active until you install it):

```vim
:CcPeekInstall    " copies hooks/cc-peek-wrap.sh into ~/.claude/hooks
                  " and registers it in ~/.claude/settings.json (idempotent)
:checkhealth cc   " verifies the hook is installed and runs a smoke test
```

Then, while the agent is running a long Bash call:

```vim
:CcPeek           " opens a float; q or <Esc> closes it
```

`:CcPeekUninstall` removes the matcher entry from `settings.json`.

### Security & disclosure

Bash output may contain secrets the command prints (tokens, API keys, build
logs). cc-peek lands those bytes on disk so `:CcPeek` can tail them.

- Logs live under your **per-user** cache dir (`$XDG_CACHE_HOME/cc-peek/`
  or `~/.cache/cc-peek/`) — never `/tmp`.
- The hook runs `umask 077` before creating anything, so files are mode
  `0600` and per-session dirs are `0700`.
- `session_id` and `tool_use_id` are validated against `^[A-Za-z0-9_-]+$`
  before being substituted into a path; malformed payloads fall through
  unwrapped.
- The per-session dir is removed when its cc.nvim session is closed; a
  bounded lazy GC also prunes any abandoned dirs older than 1 hour on the
  next `:CcPeek`.

If you'd rather not have Bash output materialize on disk at all, run
`:CcPeekUninstall`.

## Slash command completion

In the prompt buffer, type `/` at the start of a line to trigger completion.
Sources (merged, project overrides user overrides session):

1. Built-ins + skills from the running session's system/init message
2. `~/.claude/commands/*.md` (YAML frontmatter `description:` used as detail)
3. `<cwd>/.claude/commands/*.md`
4. cc.nvim client-side commands (e.g. `/rename`), intercepted in the plugin
   and not forwarded to the agent; yielded to upstream if the SDK ever
   claims the same name

Works with nvim-cmp (registered as source `cc_slash`) or via buffer-local
`omnifunc` (`<C-x><C-o>`) for users without nvim-cmp.

### Runtime model and effort

Use `/model <model>`, `:CcModel <model>`, `/effort <level>`, or
`:CcEffort <level>` to change the active session between turns. The slash
commands are handled by cc.nvim and are not sent to the agent. With no
argument, these commands report the current selection.

Runtime model changes stay within the active provider. If a Claude session is
given a recognized Codex model, or vice versa, cc.nvim rejects the change and
suggests starting a new session with `:CcNew <model>`.

Effort accepts `low`, `medium`, `high`, `xhigh`, `max`, or `auto`. Claude
applies model and effort changes over its live control channel; Codex includes
the selected values on the next `turn/start` request. Codex maps `max` to
`xhigh`, and `auto` omits the per-turn override. Runtime choices are scoped to
one cc.nvim instance and are not written back to your setup.

## Statusline

The output window gets its own statusline (requires `laststatus=2`, which
cc.nvim sets automatically when attaching). The default format shows:

- A spinner glyph (nerdfont or braille, auto-detected) while the agent is
  working — active from user submit through the final `result` message,
  covering tool calls and permission prompts. Shows `interrupting…` while
  a `:CcStop` is in flight and awaiting the CLI's acknowledgement.
- `unread` when the last turn finished and you have not viewed the instance since.
- Cumulative session tokens (input + output)
- Permission mode
- Current model, with a provider-aware icon
- Reasoning effort
- Current git branch and PR number (if any)
- Session name / `remote` while Remote Control is connected (`remote…` while reconnecting)

As the output window narrows, the default formatter drops whole components
according to `statusline.priorities`. The first entry has the highest priority
and is the last to disappear. This controls visibility only; the components'
visual order does not change. A valid list contains each of `activity`,
`tokens`, `mode`, `model`, `effort`, `git`, `session_name`, and
`remote_control` exactly once.

Provide `statusline.format = function(state) ... end` to build your own.
The `state` table exposes `state` (lifecycle below), `provider`, `is_thinking`,
`spinner_frame`, `interrupt_pending`, `total_tokens`, `input_tokens`, `output_tokens`,
`cost_usd`, `mode`, `branch`, `pr`, `model`, `cli_version`, `session_name`,
`session_id`, `remote_control` (boolean), `remote_control_state` (bridge state),
`awaiting_permission`, and the current output `window_width`. Custom
formatters are not shortened automatically; they can use `window_width` to
implement their own responsive layout. Return a string using standard Neovim
statusline syntax.

`:CcStop` (or `<C-c>`) sends a stream-json `control_request` with
`subtype: interrupt` on stdin. The process stays alive for the next turn;
"Interrupted" only renders once the CLI acknowledges via `control_response`.
For either provider, the end-of-turn stamp includes the timestamp and elapsed
time, but omits cost and token counts because interrupted-turn usage is not
reliable.

### Instance lifecycle and external agents

`require('cc').list_instances()` returns JSON-safe snapshots for external
agent tools, including callers using `nvim --remote-expr`.
`awaiting_permission` is a boolean, and `pending_permissions` is a list of
`{ request_id, tool_name, input, opened_at }` for pending tool approval floats.
`permissionMode` is the CLI's live mode (from `init` and mode changes), or
null before the first `init`. `peerHolds` is a list of
`{ messageUuid, from, fromName, state, cause, outcome, at }` for cross-session
messages the CLI held (`state = 'held'`) or dropped (`'dropped'`, with an
`outcome` such as `expired`); see Held messages.
These snapshots contain no callable handles. Use
`require('cc').resolve_permission(request_id, 'allow'|'deny', message)` to answer
by ID across instances. It returns `false` for an unknown/already resolved ID
or invalid behavior, and `true` when answered. Allow means allow once.

The snapshot's `state`, `:CcStatus`, and statusline lifecycle share this precedence:

| State | Meaning |
| --- | --- |
| `exited` | The provider process is no longer alive. |
| `waiting` | The agent needs user input: an open prompt, or a prompt that timed out unanswered (see Timed-out prompts). |
| `interrupting` | A turn interruption is pending. |
| `working` | A turn is active. |
| `delegating` | A linked child agent is busy (see Delegation below). |
| `monitoring` | Background tasks are still running. |
| `unread` | The last turn finished and you have not viewed the instance since. |
| `starting` | The agent has no session ID yet. |
| `ready` | The agent is idle with no unseen finished turn. |

Each snapshot also carries `unseen`, a boolean that is true whenever the
instance has output you have not viewed, whatever its `state`. `state` says
`unread` only when nothing busier applies, so a `delegating` parent with a
report waiting reports `unseen = true`; a display can show that as unread
while the state still tells grandparents the parent is busy.

Entering either the output or prompt buffer marks the instance seen, including
navigation through `require('cc').focus_instance(output_bufnr)`. A turn finishing
in the current instance is seen immediately while Neovim is focused; returning
focus also marks that instance seen.

`:CcMarkUnread` (or `require('cc').mark_unread(bufnr)` with an output or prompt
buffer) flags an instance `unread` until you next view it, like Slack's "Mark
unread". Busier states still take precedence, so a working agent shows
`unread` once its turn ends. The flag is not saved across restarts.

To react to state changes without polling, subscribe to `User CcStateChanged`.
It fires once per transition, with `data = { bufnr, prompt_bufnr, state,
previous }` where `bufnr` is the output buffer and `previous` is `nil` on an
instance's first event:

```lua
vim.api.nvim_create_autocmd('User', {
  pattern = 'CcStateChanged',
  callback = function(ev) print(ev.data.bufnr, ev.data.previous, '->', ev.data.state) end,
})
```

`User CcUnseenChanged` fires when `unseen` flips, with `data = { bufnr,
prompt_bufnr, unseen }`. It covers changes `CcStateChanged` misses, such as
viewing a parent that stays `delegating`.

Renames fire `User CcRenamed` instead, once per change of the name
`list_instances()` reports, with `data = { bufnr, prompt_bufnr, name,
previous, transient }`. `transient = true` marks auto-rename's placeholder
(`auto_rename.placeholder`), shown while the title is generated; the real
title follows as a second event with `transient = false`. `name` is `nil`
when the placeholder is cleared because auto-rename failed. A resumed
session fires once with its stored title.

### Delegation

An agent that hands work to other agents shows `delegating` while any of
them is busy. The parent owns the link; the child's cc.nvim needs no
delegation code, so a child on an older cc.nvim is tracked too.

The `agents` CLI makes the link (`agents new`, `agents send`): it registers
the child in the parent's Neovim with
`require('cc.delegation').register_bufnr(parent_bufnr, { key, socket,
nvim_pid, bufnr, session_id, state })`, where `key` is the child's
`<nvim-pid>:<output-bufnr>`, then installs a forwarder in the child's Neovim.
The forwarder is an autocmd on `User CcStateChanged` that sends the child's
state and a sequence number to the parent with `rpcnotify`.
`unregister_bufnr(parent_bufnr, child_key)` drops a child. Pushes for
unregistered children, stale sequence numbers, and a parent buffer that now
holds another session are ignored.

The parent is `delegating` while at least one child is `starting`,
`working`, `waiting`, `interrupting`, `monitoring`, or itself `delegating`,
so nesting composes when the child runs this version. A child going `ready`,
`unread`, or `exited` clears its share. The link outlives idle turns: any
later turn the child runs makes the parent `delegating` again, until the
child is detached or closes. Busier local states win, so a parent mid-turn
shows `working`. `list_instances()` adds `delegateCount` (busy children) and
`children` (`{ key, sessionId, state, nvimPid }`) to each snapshot.

Closing an instance (`close`, `:CcNew` in its windows, quitting Neovim) now
fires a final `CcStateChanged` with `state = 'exited'` and `closed = true`
before the instance is removed, so any subscriber hears about it.

Nothing runs on a timer. Gaps are repaired during activity that already
happens: `list_instances()` drops children whose Neovim pid is dead (a
failed `kill(pid, 0)` other than ESRCH counts as alive), and a parent's turn
start and end ask its children's forwarders to push again. The `agents`
inventory compares both sides across Neovims and repairs the rest.

### Driving sessions from outside Neovim

These functions let a shell script or another agent create, prompt, read,
interrupt, and close sessions in a running Neovim over `nvim --server <socket> --remote-expr`.
Every one returns its result or `nil, err` (`false, err` for the boolean ones)
rather than relying on `vim.notify`, so callers can branch on the answer.

```lua
---@return integer? output_bufnr, string? err
require('cc').open({
  provider = 'claude',          -- or 'codex'; a model that implies a provider wins
  model = 'opus', effort = 'high', permission_mode = 'acceptEdits', remote = false,
  cwd = '~/src/project',        -- spawn directory (default: getcwd())
  name = 'api-test',            -- session title, same path as :CcRename
  prompt = 'Reply with pong',   -- submitted as the first turn
  focus = false,                -- default true
})
---@return boolean ok, string? err
require('cc').send_prompt(output_bufnr, 'text')
---@return string? text, string? err
require('cc').get_last_assistant_message(output_bufnr)
---@return integer? prompt_bufnr, string? err
require('cc').prompt_bufnr(output_bufnr)
---@return boolean ok, string? err
require('cc').submit(output_bufnr)  -- submit and clear the prompt buffer; no arg: the current instance
---@return boolean ok, string? err
require('cc').stop(output_bufnr)    -- interrupt the turn; no arg: the current instance
---@return boolean ok, string? err
require('cc').close(output_bufnr)   -- no arg: the current instance, as before
```

`focus = false` creates the output as a hidden listed buffer and leaves the
current window alone. The instance still appears in `list_instances()` and the
buffer sidebar, and opening the buffer later builds the prompt companion the
usual way. Either the output or the prompt bufnr identifies an instance for
`send_prompt`, `get_last_assistant_message`, `prompt_bufnr`, `submit`, `stop`,
and `close`.

`prompt_bufnr` gives a caller of `open` the new session's prompt buffer to
write into. `submit` is `:CcSend` for a target instance: it sends what is in
that prompt buffer and clears it, and returns `false, err` with `prompt is
empty` or the `send_prompt` refusals when nothing was sent.

`stop` is the same interrupt as `<C-c>` and `:CcStop`: the turn ends and the
process stays alive for the next prompt. It returns `false, err` with
`no turn active`, `interrupt already pending`, or `no cc.nvim instance owns
buffer N` when nothing was sent.

`send_prompt` runs the same pipeline as submitting from the prompt buffer:
client-side slash commands (`/rename`, `/model`, `/effort`) are handled
locally, the first prompt of an unnamed session triggers auto-rename, and a
prompt is refused while a turn is active. `get_last_assistant_message`
returns the text of the most recent assistant message that contains text,
for both providers. It only sees replies received while this Neovim has been
running; history replayed by `:CcResume` is not included.

Two things to know when polling from a script. A background instance whose
turn just finished reports `unread`, not `ready`, because nobody has viewed
it, so treat both as idle. And `luaeval` returns only the first Lua value, so
wrap a call in `vim.json.encode({ ... })` when you need the error too.

The session below was driven end to end this way against a headless Neovim
started with `nvim --headless --clean -u tests/minimal_init.lua --listen /tmp/cc-api-test.sock`:

```bash
S=/tmp/cc-api-test.sock
# open → prints the output bufnr (2)
nvim --server $S --remote-expr "luaeval('require(\"cc\").open(_A)', json_decode('{\"focus\": false, \"name\": \"api-test\", \"prompt\": \"Reply with the single word pong\"}'))"
# poll until the state leaves working/starting (it lands on unread)
nvim --server $S --remote-expr "luaeval('require(\"cc\").list_instances()[1].state')"
# read the reply → pong
nvim --server $S --remote-expr "luaeval('require(\"cc\").get_last_assistant_message(2)')"
# send another turn; the list form keeps both return values → [true]
nvim --server $S --remote-expr "luaeval('vim.json.encode({require(\"cc\").send_prompt(_A[1], _A[2])})', [2, 'Now reply with the single word ping'])"
# while that turn runs → [false,"agent turn in progress — wait for it to finish or interrupt first"]
nvim --server $S --remote-expr "luaeval('vim.json.encode({require(\"cc\").send_prompt(_A[1], _A[2])})', [2, 'too soon'])"
# close → [true]; a second close → [false,"no cc.nvim instance owns buffer 2"]
nvim --server $S --remote-expr "luaeval('vim.json.encode({require(\"cc\").close(2)})')"
```

## Session history

Claude Code stores conversations at
`~/.claude/projects/<encoded-cwd>/<session-id>.jsonl`; Codex exposes its
threads through `codex app-server`. History pickers merge both sources and
show a provider column.

- `:CcContinue` picks up the most recent session for your current directory
- `:CcResume` and `:CcHistory` open a picker of all sessions in the current cwd
- `:CcResume claude` / `:CcResume codex` filter the picker by provider
- `:CcHistory!` opens a picker across every project and provider
- `:CcResume <id>` jumps to a specific session
- `:CcResume <id> remote[=name]` also enables Remote Control (see above)

When resuming, the prior transcript is re-rendered into the output buffer
(with inline diffs, tool calls, etc.) before the live session picks up.
Records are capped at `history_max_records` to keep long sessions snappy.

### Sessions already running elsewhere

Resuming a Claude session that is still live in another process (another
Neovim, a terminal `claude`) would run it twice, with both copies writing
one transcript. Before resuming, cc.nvim reads
`~/.claude/sessions/<pid>.json` (under `$CLAUDE_CONFIG_DIR` when set),
which every running `claude` writes, and treats an entry as live only if
its pid is still running. When a live process holds the session, cc.nvim
names its pid, tmux window, and session name, and asks whether to resume
anyway or cancel. The history picker marks those sessions with
`resume_guard.picker_marker`. Set `resume_guard.enabled = false` to turn
the check off. Codex sessions are not checked.

### Renaming a session

Give the current session a custom title with either `/rename <name>` in
the prompt buffer or `:CcRename <name>` from anywhere. The slash form is
intercepted client-side (not forwarded to the agent); both share the same
code path. With a live Claude process the rename is sent to the CLI as a
`rename_session` control request, which appends a `custom-title` record to
the session's JSONL file (the same format the upstream TUI uses, so renames
round-trip between the two) and retitles the claude.ai session when Remote
Control is on. Without a live process cc.nvim appends the record itself.
The new title surfaces in:

- the statusline `session_name` segment
- the `:CcHistory` picker (preferring `custom-title` > `ai-title` > first
  user message)
- the prompt buffer name (`cc-<name>`), since it's the only buflisted
  surface and therefore the one your buffer list sees

### Auto-rename

The first prompt of a brand-new session is fed to a one-shot provider
invocation (`claude -p --model haiku` or ephemeral `codex exec`) that
returns a short descriptive title.
The result is applied through the same `/rename` code path, so the
generated name is persisted as a `custom-title` record and round-trips
with the upstream TUI. Skipped on resumed sessions (they already have a
title), on fixture sessions, and when you've already typed `/rename`
yourself.

While the subprocess is in flight the statusline shows a placeholder
(default `auto-generating-name...`) so you know a name is being chosen;
it's display-only and never persisted. The whole feature is configurable
via `auto_rename` — flip `enabled = false` to turn it off, or rewrite
`prompt` to ask for CamelCase / sentence case / a different style. The
`validate` hook gives you final say over the model's output before it
lands. Configure the naming model with
`providers.<provider>.auto_rename_model`. Claude defaults to `haiku`;
Codex defaults to nil, so the CLI's default model does the naming. A small
model keeps renames fast and cheap.

## Codex CLI support

Setting `provider = 'codex'` backs sessions with OpenAI's Codex CLI instead
of Claude Code. cc.nvim spawns `codex app-server` (the JSON-RPC interface
Codex provides for rich clients) and translates its thread/turn/item events
into the same buffers, folds, and statusline used for Claude.

What works with Codex: prompting and streamed responses, reasoning summaries
(rendered as thinking blocks), command execution and file changes (rendered
as Bash/Edit tool calls with the server-supplied diff), MCP calls, web
search, plan updates, interruption (`<C-c>` sends `turn/interrupt`),
approvals (command and file-change approval prompts reuse the permission
float; `a` → accept, `A` → accept for session, `d`/`q` → decline), token
usage in the statusline and per-turn cost line, `:CcResume`/`:CcHistory`/
`:CcContinue` (via `thread/list` + `thread/resume`), `/rename` (via
`thread/name/set`), and runtime `/model` and `/effort` changes. Model and
effort selections are included on the next turn; `max` maps to `xhigh`.

Deliberately Claude-only: permission modes and Shift+Tab cycling (configure
`providers.codex.approval_policy` / `sandbox` instead), `:CcPlan` plan mode,
Remote Control (`:CcRemote`), `:CcPeek` and its PreToolUse hook,
provider-advertised slash commands and skills, auto-rename, and USD cost (Codex does not report cost; the statusline hides it).
Commands gated on these explain why instead of failing silently.

Codex approval and sandbox behavior comes from your `~/.codex/config.toml`
unless overridden per-session with `providers.codex.approval_policy` and
`providers.codex.sandbox`. New sessions use the configured provider unless
their model identifies another provider; history selections resume with the
provider that owns the selected session. A direct `:CcResume <id>` uses the
configured provider because an ID alone carries no provider metadata.
Verified against codex-cli 0.144.x; run `:checkhealth cc` to validate the
binary, app-server support, and auth.

## Highlights

Default highlight groups (all linked to existing groups so your colorscheme
drives them):

| Group | Default link |
|---|---|
| `CcUser` | `Function` |
| `CcAgent` | `String` |
| `CcTool` | `Constant` |
| `CcToolInput` | `Normal` |
| `CcOutput` | `Type` |
| `CcActivity` | `Type` |
| `CcError` | `ErrorMsg` |
| `CcCost` | `Comment` |
| `CcNotice` | `WarningMsg` |
| `CcHook` | `Comment` |
| `CcPermission` | `WarningMsg` |
| `CcCaret` | `Comment` |
| `CcDiffAdd` | `DiffAdd` |
| `CcDiffDelete` | `DiffDelete` |
| `CcDiffHunk` | `DiffChange` |
| `CcStl` | (fg `#9aa5b1`) — statusline base |
| `CcStlTokens` | (fg `#a9e39a`) — token count segment |
| `CcStlMode` | (fg `#e6c07b`) — permission-mode segment |
| `CcStlModel` | (fg `#E4A853`) — unknown-provider model fallback |
| `CcStlModelClaude` | (fg `#E4A853`) — Claude model segment |
| `CcStlModelCodex` | (fg `#ffffff`) — Codex model segment |
| `CcStlEffort` | (fg `#ece95a`) — reasoning-effort segment |
| `CcStlBranch` | (fg `#c3a6ff`) — git branch / PR segment |

Override any of them in your colorscheme or via `vim.api.nvim_set_hl`.

## Architecture

Sessions are backed by a provider (`lua/cc/providers/`): `claude` (default)
or `codex`. Providers own their subprocess, wire protocol, and approval
encoding; the shared buffer rendering, folding, prompt, and statusline code
never sees provider messages. The Codex provider speaks JSON-RPC to
`codex app-server`; the rest of this section describes the Claude provider.

cc.nvim spawns the configured Claude command as a persistent bidirectional
subprocess. Bare command names resolve aliases from a Bash login profile, so
`cmd = 'cc'` can use an alias such as `alias cc='claude --chrome'`:

```
claude -p --input-format stream-json --output-format stream-json \
       --permission-prompt-tool stdio \
       --include-partial-messages --include-hook-events --verbose \
       [--forward-subagent-text] [--resume <id>] [--permission-mode <mode>]
```

NDJSON flows in both directions:

- **stdout**: SDK messages (`system`, `stream_event`, `assistant`, `user`,
  `result`, `control_request`, `tool_progress`, `hook_*`, `task_*`, …)
- **stdin**: user messages and `control_response` for permission prompts

This is the same wire protocol the official Claude Agent SDK uses internally,
so all Claude Code features — auth, skills, hooks, MCP, CLAUDE.md — work
automatically.

Pure Lua. Uses `vim.uv.spawn()` for pipe-level control and `vim.schedule()`
to bridge libuv callbacks to the Neovim main loop.

## Testing

cc.nvim has a test suite built on [mini.test](https://github.com/echasnovski/mini.nvim/blob/main/readmes/mini-test.md)
(vendored as a git submodule). Each test spawns a fresh Neovim child process
for full isolation.

### Running tests

```bash
./tests/run.sh                        # all unit specs (minimal config, ~12s)
./tests/run.sh output_rendering       # filter unit specs by spec file pattern
./tests/run.sh --config=rob           # run with Rob's full Neovim config
./tests/run.sh --e2e                  # all e2e specs (real child nvim, slower)
./tests/run.sh --e2e viewport         # filter e2e specs by pattern
./tests/run.sh --visual simple_text   # render a fixture, print visual dump
./tests/run.sh --capture my_feature   # launch nvim with :CcDumpNdjson pre-armed
```

The suite has two tiers:

- **Unit specs** (`tests/cases/`) — fast, child-process isolation per case
  via `mini.test`. Drive cc.nvim modules directly through their public Lua
  API. Default `./tests/run.sh` runs these.
- **End-to-end specs** (`tests/e2e/cases/`) — drive a real child Neovim
  process over RPC, exercise the full event loop (autocmds, vim.schedule,
  vim.defer_fn, redraw cycles), and assert against actual viewport state
  (topline, line('w$'), winline). Opt-in with `--e2e` because each case
  spawns a subprocess and waits on real timing.

### Test structure

```
tests/
├── run.sh                  # entrypoint — supports --config, --e2e, --visual, --capture, pattern filter
├── minimal_init.lua        # clean rtp: only cc.nvim + mini.nvim + $VIMRUNTIME
├── rob_init.lua            # sources ~/.config/nvim/init.lua (full user config)
├── helpers.lua             # render_fixture(), replay_streaming(), visual_dump(), assertion helpers
├── cases/                                  # unit specs (mini.test, in-process child)
│   ├── output_rendering_spec.lua    # user/agent turn headers, text rendering
│   ├── fold_spec.lua                # fold levels 0-4, tool groups, :CcFold, foldtext summaries
│   ├── diff_rendering_spec.lua      # Edit/Write/MultiEdit diffs
│   ├── highlight_spec.lua           # CcXxx highlight group defaults
│   ├── caret_spec.lua               # ▾/▸ extmark sync with fold state
│   ├── tool_timers_spec.lua         # shared tool clock, hidden/stale header writes
│   ├── render_cost_spec.lua         # one-insert subagent tools, fold-close view, foldtext index, tail append
│   ├── icons_spec.lua               # per-tool icon resolution + nerdfont detection
│   ├── interactive_spec.lua         # AskUserQuestion, permissions, MCP elicitation
│   ├── interrupt_spec.lua           # :CcStop control_request / control_response flow
│   ├── statusline_spec.lua          # output-window statusline format + state
│   ├── statusline_spinner_spec.lua  # spinner timer lifecycle and frame resolution
│   ├── streaming_spec.lua           # streaming-only types: hooks, tool_progress, api_retry, etc.
│   ├── history_resume_spec.lua      # :CcResume transcript re-rendering
│   ├── resume_guard_spec.lua        # live-session check before :CcResume
│   ├── process_integration_spec.lua # full pipeline via fake_claude.sh subprocess
│   ├── provider_spec.lua            # provider interface contract + selection
│   ├── codex_provider_spec.lua      # codex JSON-RPC protocol (stubbed transport)
│   └── codex_integration_spec.lua   # codex pipeline via fake_codex.sh subprocess
├── e2e/                                    # end-to-end specs (RPC-driven child nvim)
│   ├── harness.lua                  # spawn(), wait_for(), viewport(), sample_during_stream()
│   └── cases/
│       ├── viewport_spec.lua            # terminal-state after open/stream/resume cycle
│       ├── viewport_stress_spec.lua     # continuous viewport sampling during streaming
│       ├── sweep_spec.lua               # hostile fixture × {height,cols,delay,config} sweep
│       ├── fold_flash_spec.lua          # tool-Output fold flash + view drift regression
│       └── captured_replay_spec.lua     # generic replay (gated by CC_REPLAY_FIXTURE env)
├── fixtures/
│   ├── jsonl/              # 18 JSONL fixtures (resume path — curated from real sessions)
│   ├── ndjson/             # 18 NDJSON fixtures (streaming path — captured via :CcDumpNdjson)
│   ├── codex/              # codex app-server JSON-RPC captures (from a live session)
│   ├── fake_claude.sh      # bash replay script — emits an entire fixture in one go
│   ├── fake_claude_slow.sh # variant with CC_TEST_DELAY_MS between lines (real streaming timing)
│   ├── fake_claude.lua     # nvim-l replay script (alternative)
│   └── fake_codex.sh       # canned codex app-server JSON-RPC responder (+ fake_codex.lua)
├── CLAUDE_CODE_FEATURES.md # raw Claude Code feature set audit
└── FEATURE_AUDIT.md        # cross-reference: CC features × cc.nvim coverage × test tiers
```

### Two fixture paths

Tests exercise two code paths that mirror how the plugin actually works:

- **JSONL (resume path):** `helpers.render_fixture()` loads a `.jsonl` file
  through `history.read_transcript()` → `output:render_historical_record()`.
  Tests the final rendered state of a conversation. This is the same path
  `:CcResume` uses.

- **NDJSON (streaming path):** `helpers.replay_streaming()` feeds a `.ndjson`
  file through `parser:feed()` → `router:dispatch()` → output rendering. Tests
  the live streaming code path including streaming-only message types (hook
  events, `tool_progress`, `result`/cost, `task_started`, `api_retry`,
  `rate_limit_event`, API-error notices, compact notices, plan mode).

### Capturing new fixtures

Use `:CcDumpNdjson <path>` during a live session to tee raw NDJSON bytes from
the `claude` subprocess to a file. This captures real streaming data for new
test fixtures:

```bash
# Interactive capture — opens cc.nvim with dump pre-armed
./tests/run.sh --capture my_new_feature
# Have a conversation that exercises the feature, then :qa!
# Fixture saved to tests/fixtures/ndjson/my_new_feature.ndjson
```

For JSONL fixtures, extract the relevant segment from a session file at
`~/.claude/projects/<encoded-cwd>/<session-id>.jsonl`.

### Visual dump mode

For debugging and development, `--visual` renders a fixture and prints an
annotated dump showing buffer lines, fold levels, highlight groups, and
extmarks — without running any assertions:

```bash
./tests/run.sh --visual tool_edit
```

```
  1 [fl=1    hl=CcUser       ] ▾ User:
  2 [fl=     hl=             ]     Fix auth bug
  3 [fl=1    hl=CcAgent      ] ▾ Agent:
  4 [fl=     hl=             ]     I'll look into it.
  5 [fl=2    hl=CcTool       ]   ▸ 📖 Read: src/auth.ts
      extmark=[('▸ ','CcCaret')]
```

### Writing tests

Tests use `mini.test` with child-process isolation. A typical test:

```lua
local helpers = require('tests.helpers')
local T = MiniTest.new_set()

T['render simple text'] = function()
  local child = helpers.new_child()
  helpers.render_fixture(child, 'simple_text')   -- JSONL resume path
  local lines = helpers.get_buffer_lines(child)
  MiniTest.expect.equality(lines[1], '▾ User:')
  child.stop()
end

T['stream simple text'] = function()
  local child = helpers.new_child()
  helpers.replay_streaming(child, 'simple_text')  -- NDJSON streaming path
  local lines = helpers.get_buffer_lines(child)
  MiniTest.expect.equality(lines[1], '▾ User:')
  child.stop()
end

return T
```

Available assertion helpers in `tests/helpers.lua`: `get_buffer_lines()`,
`get_fold_levels()`, `get_extmarks()`, `get_hl_at()`, `get_syn_stack()`,
`get_session_state()`.

### Writing e2e tests

E2E specs use a different harness because viewport behavior (topline,
fold collapse timing, follow-tail anchoring) only emerges from a real
event loop. The harness spawns `nvim --headless --listen <sock>` and
talks to it over an RPC channel. A typical e2e test:

```lua
local h = dofile('tests/e2e/harness.lua')
local T = MiniTest.new_set({
  hooks = {
    pre_case = function() _G.child = nil end,
    post_case = function()
      if _G.child then _G.child:close(); _G.child = nil end
    end,
  },
})

T['view stays bottom-pinned during stream'] = function()
  _G.child = h.spawn({ lines = 20, columns = 100 })
  h.open_with_fixture(_G.child, 'large_read', { slow_delay_ms = 8 })
  _G.child:wait_for(function(c) return c:find_winid_for_buf('cc-nvim-output') end)
  local winid = _G.child:find_winid_for_buf('cc-nvim-output')

  local samples = h.sample_during_stream(_G.child, winid, { interval_ms = 8 })
  h.assert_trace_pinned(samples)             -- check invariant on every stable sample
  h.assert_pinned_to_bottom(_G.child, winid) -- final state
end

return T
```

Harness API surface (`tests/e2e/harness.lua`):

- `h.spawn({ config, lines, columns, env })` → child handle.
- `child:lua(code, args)` / `:eval(expr)` / `:cmd(cmd)` / `:keys(keys)` —
  send work into the child.
- `child:viewport(winid)` — snapshot `topline`, `botline`, `winline`,
  `cursor_line`, `last_line` after a `:redraw!`.
- `child:wait_for(predicate, timeout_ms)` / `:sleep(ms)` — block without
  draining the parent's `vim.schedule` queue (uses `fast_only=true` so
  mini.test's reporter doesn't `cquit` the child mid-test).
- `h.open_with_fixture(child, name, { slow_delay_ms })` — drive a real
  subprocess via `fake_claude.sh` (whole-fixture replay) or
  `fake_claude_slow.sh` (one NDJSON line at a time, configurable delay).
- `h.sample_during_stream(...)` + `h.assert_trace_pinned(...)` — sample
  viewport continuously; assert the bottom-pin invariant on every
  stable sample.
- `h.assert_pinned_to_bottom(child, winid)` — checks `botline ==
  last_line` and `cursor == last_line`. Deliberately does NOT assert
  `winline == winheight` because wrap=on can leave unavoidable empty
  rows that aren't drift.

Two non-obvious harness choices:

1. **No `nvim_ui_attach`** — calling it over the sockconnect channel
   turns it into a UI channel and breaks subsequent RPC requests.
   Viewport math (`line('w0')`, `winsaveview`, etc.) works correctly
   without a UI as long as `:redraw!` runs before sampling, which
   `child:viewport()` does internally.
2. **All wait paths use `vim.wait(..., fast_only=true)`**. Otherwise
   the parent's `vim.schedule` queue (notably mini.test's
   `reporter.finish`) drains while we wait — which calls `cquit` and
   SIGTERMs the child mid-test.

One headless-mode artifact worth knowing about: in `nvim --headless
--listen` without UI attach, foldexpr is never invoked even after
`:redraw!`, so `foldclosed()` returns `-1` for folds that should
exist. If you need to query fold state in an e2e spec, force
re-evaluation first via `vim.fn.win_execute(winid, 'silent! normal!
zX', true)` — see the comment in `fold_flash_spec.lua` for context.

## Troubleshooting

Run `:checkhealth cc`. It verifies Neovim ≥ 0.10, libuv, and the configured
provider, then runs provider-specific checks:

- **claude:** binary in `$PATH`, version ≥ 2.1, `claude auth status` succeeds
- **codex:** binary in `$PATH`, `codex app-server` subcommand available,
  `providers.codex.approval_policy` / `sandbox` values are valid,
  `codex login status` succeeds

If slash completion doesn't trigger: ensure nvim-cmp is loaded before cc.nvim
sources its `plugin/cc.lua`, or fall back to `<C-x><C-o>` manually.

If carets don't appear: you need Neovim 0.10+ for inline `virt_text`.

## Is this a pile of vibe coded slop?

Yes. Help me improve it: [CONTRIBUTING.md](CONTRIBUTING.md)

## Status

Feature-complete against the original plan. Small known gaps:

- Telescope picker for `:CcHistory` (current picker is `vim.ui.select`)
- Visual-selection context in `:CcSend` (include selection as file:line ref)

See [todo.md](todo.md) for current progress/informal roadmap.
