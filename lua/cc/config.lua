local M = {}

---@class cc.PermissionPromptEvent
---@field kind 'permission'|'denial' 'denial' for a tool call the auto-mode classifier already blocked
---@field reason string? classifier's reason (denials only)
---@field tool_use_id string? blocked tool call (denials only)
---@field agent_id string? subagent that made the blocked call (denials only)
---@field provider 'claude'|'codex'|string
---@field session_id string?
---@field session_name string?
---@field prompt_bufnr integer?
---@field output_bufnr integer?
---@field output_bufname string? basename shown by buffer-list integrations
---@field tool_name string
---@field input table?
---@field request_id string|number? control request ID
---@field stage integer? 1-based timeout stage; nil for opening/resolution
---@field opened_at number? epoch seconds
---@field elapsed number? seconds since opening (monotonic)
---@field resolve fun(behavior: 'allow'|'deny', message: string?): boolean
---@field enable_remote fun(): boolean true if an enable was sent
---@field disable_remote fun(): boolean true if a disable was sent
---@field remote_enabled_by_stage boolean? set on resolution
---@field behavior 'allow'|'deny'|nil resolved decision; nil if unknown remotely
---@field source 'local'|'remote'|'api'|'closed'|'superseded'|nil set on resolution
---@field timed_out boolean? set on resolution when a timeout stage resolved it

---@class cc.PermissionTimeout
---@field after number seconds from opening or the preceding stage firing
---@field callback fun(event: cc.PermissionPromptEvent)

---@class cc.Config
---@field limits_log string|false|nil
local defaults = {
  -- Auto-rename: on the first prompt of a new session, ask the active
  -- provider for a short descriptive title and apply it via `/rename`.
  -- Skipped on resumed sessions (those already have a name) and on fixtures.
  --   prompt: template sent to the naming command. `${prompt}` is substituted
  --     with the user's first prompt text. Override to change output style
  --     (e.g. CamelCase, sentence case, language, length).
  --   Naming models are configured with
  --   providers.<provider>.auto_rename_model.
  --   timeout_ms: kill the rename subprocess if it has not exited by then.
  --   validate: function(raw_output) -> string | nil. Sanitizes / validates
  --     the model's stdout before it is applied. Return nil to reject.
  --     nil here uses the built-in sanitizer: trim, strip surrounding
  --     quotes, drop trailing lines, cap at 64 chars.
  auto_rename = {
    enabled = true,
    -- Display-only title while the rename subprocess is in flight.
    -- Set to false or '' to disable.
    placeholder = 'auto-generating-name...',
    prompt = 'Generate a very short, descriptive kebab-case name (2-5 hyphenated lowercase words) for this user prompt. Return only the name — no commentary, no quotes, no trailing punctuation.\n\nPrompt: ${prompt}',
    timeout_ms = 30000,
    validate = nil,
  },

  -- 'cursorline' in the output window. Off by default: the cursor follows
  -- the streaming line, so it would paint each paragraph as it arrives.
  -- When on, only the cursor's screen row is highlighted.
  cursorline = {
    output = false,
  },

  -- Folding: 0=turn headers, 1=agent text with tool groups and lone tools
  -- collapsed, 2=group tool headers and lone tool inputs, 3=grouped tool
  -- inputs and lone tool results, 4=all.
  default_fold_level = 2,

  -- function(info) -> string; nil uses output.default_foldtext.
  foldtext = nil,

  -- Highlight overrides for cc-owned groups.
  highlights = {
    fold = nil, -- any nvim_set_hl spec, e.g. { fg, bg, italic, link, ... }
  },

  -- Maximum transcript records rendered when resuming.
  history_max_records = 500,

  keymaps = {
    clear_prompt = '<C-l>',
    cycle_permission_mode = '<S-Tab>',
    goto_output = 'go',
    goto_prompt = 'gp',
    interrupt = '<C-c>',
    submit = '<CR>',
    submit_keypad = '<kEnter>', -- keypad Enter (fn+Return on a MacBook); nil → off
  },

  layout = 'horizontal', -- 'horizontal' | 'vertical'

  -- Append every rate-limit reading from either provider to this JSONL
  -- file (one line per window: ts, provider, window, used_pct, resets_at,
  -- status, plan). nil → off.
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

  -- Models cache written by :CcModelsUpdate; the source of :CcModel/:CcNew
  -- model completion. nil → stdpath('data') .. '/cc/models.json'.
  models_path = nil,

  -- Called once when a tool permission prompt opens. Intended for
  -- integrations such as desktop notifications; callback errors are
  -- reported without interrupting the permission flow.
  -- function(event: cc.PermissionPromptEvent)
  on_permission_prompt = nil,

  -- Sequential stages for an unanswered tool permission prompt. Each delay
  -- is in seconds from opening / the previous stage firing. Errors are
  -- reported without interrupting the prompt; resolution cancels all stages.
  ---@type cc.PermissionTimeout[]
  permission_timeouts = {},

  -- Called once on any resolution, including remote answers and teardown.
  ---@type fun(event: cc.PermissionPromptEvent)?
  on_permission_resolved = nil,

  -- When a permission float opens on its own. 'always': as soon as the
  -- request arrives, over whatever window is current. 'visible': only when
  -- the current window shows that instance's output or prompt; otherwise
  -- the request waits (statusline, on_permission_prompt, timeout stages all
  -- run) until you enter the instance or call focus_instance.
  ---@type 'always'|'visible'
  permission_float = 'always',

  -- `event.defer(message)` (from a timeout stage, say) answers a Claude tool
  -- prompt with a deny carrying `message`, so the agent moves on, but keeps
  -- the request queued (list_instances: deferred = true). Answering it later
  -- through resolve_permission or its float sends the agent
  -- `approved_prompt` or `denied_prompt` (now, or when its turn ends). An
  -- approval also lets the agent's retry of that exact call through once,
  -- without a prompt, within `preapproval_ttl` seconds. Placeholders:
  -- ${tool_name}, ${input} (JSON).
  permission_deferrals = {
    message = 'Deferred, not denied: the user has not answered this permission prompt yet, so it is queued for them. Continue other work. If they approve, you will get a message; then retry the exact same call and it will run without another prompt. If they decline, you will be told.',
    approved_prompt = 'I approved your deferred ${tool_name} call. Retry exactly this input now, unchanged; it is allowed once without a prompt.\n\n```json\n${input}\n```',
    denied_prompt = 'I declined your deferred ${tool_name} call. Do not retry it.\n\n```json\n${input}\n```',
    preapproval_ttl = 3600,
  },

  -- Auto-mode classifier blocks (system/permission_denied). The CLI denies
  -- these without asking; cc.nvim opens an Approve/Dismiss prompt through
  -- the same hooks and timeouts as tool permission prompts, with
  -- event.kind = 'denial'. Approve submits `approve_prompt` (now, or when
  -- the current turn ends). Placeholders: ${tool_name}, ${input} (JSON),
  -- ${reason}, ${where} (' inside subagent <id>' or '').
  permission_denials = {
    enabled = true,
    label = 'Blocked by auto mode',
    approve_prompt = 'Auto mode blocked this ${tool_name} call${where}. I approve it: run exactly this input, unchanged.\n\n```json\n${input}\n```',
    -- Shown when a real permission prompt for the same call replaces the
    -- float (a hook routed the retry to a prompt). %s is the tool name.
    superseded_notice = 'Auto-mode block of %s replaced by a permission prompt',
  },

  -- Advisor tool calls (server-side `advisor`; see
  -- https://code.claude.com/docs/en/advisor). Each call renders as a tool
  -- block: the header carries the status, and readable guidance or a decline
  -- reason sits in a fold below it. Placeholder: ${error_code}.
  advisor = {
    running = 'reviewing the conversation',
    reviewed = 'reviewed',
    -- Guidance came back encrypted: Claude reads it, the client cannot.
    redacted = 'reviewed (guidance encrypted)',
    declined = 'declined to advise on this request',
    unavailable = 'unavailable (${error_code})',
    guidance_label = 'Guidance:',
    reason_label = 'Reason:',
  },

  -- Workspace trust. A session started where the trust dialog was never
  -- accepted ignores the repo's .claude/settings.json (allow rules, hooks,
  -- plugins); the CLI says so only on stderr. cc.nvim shows a notice with a
  -- one-step fix and fires `User CcUntrustedWorkspace` once per instance
  -- (data: bufnr, prompt_bufnr, cwd, root, fix, line, session_name).
  -- Placeholders: ${fix}, ${root}, ${line} (the CLI's stderr line).
  untrusted_workspace = {
    enabled = true,
    notice_format = 'Untrusted workspace: ${root}/.claude settings (allow rules, hooks, plugins) are ignored. Fix: run `${fix}` in a terminal, accept the trust dialog, then restart this session.',
  },

  -- Cross-session messages the CLI parks instead of delivering
  -- (system/peer_message_hold). Most holds are permission-mode parity: the
  -- sender runs in another permission class. A headless host has no approval
  -- surface, so a held message expires undelivered unless the modes come to
  -- match. Each hold is shown as a notice and WARN, and listed in
  -- list_instances().peerHolds. Placeholders: ${from} (name, else address),
  -- ${cause}, ${outcome}.
  peer_message_hold = {
    enabled = true,
    held_format = 'Held a message from ${from} (${cause}); cc.nvim cannot approve it, so it expires undelivered',
    dropped_format = 'Message from ${from} was not delivered (${outcome})',
  },

  -- One-line summaries shown in the :CcPermissionMode picker. Keys are the
  -- CLI's mode names; override any entry to reword it.
  permission_mode_descriptions = {
    acceptEdits = 'Auto-approve edits in cwd and basic file commands; ask for the rest',
    auto = 'AI classifier approves or denies each call; prompts only when it cannot decide',
    bypassPermissions = 'Never prompts; everything runs (deny and explicit ask rules still apply)',
    default = 'Ask before anything not covered by allow rules',
    dontAsk = 'Never prompts; anything that would have asked is denied instead',
    plan = 'Read-only until you approve a plan',
  },

  prompt_height = 10,

  -- Set equal to prompt_height to disable automatic prompt growth.
  prompt_max_height = 30,

  -- Set to false or '' to disable the empty-prompt virtual text.
  prompt_placeholder = 'Write prompt here. Press <Enter> in normal mode to submit.',

  -- Active provider for new and resumed sessions.
  provider = 'claude', -- 'claude' | 'codex' | 'gemini'

  providers = {
    claude = {
      auto_rename_model = 'haiku', -- one-shot session-title model; nil → the CLI's default
      cmd = 'claude',
      effort = 'medium', -- 'low'|'medium'|'high'|'xhigh'|'max'|'auto'
      extra_args = {},
      -- Pass --forward-subagent-text so a subagent's text and thinking show
      -- in its Activity section alongside its tool calls. Set false on CLI
      -- versions that reject the flag; tool calls still stream either way.
      forward_subagent_text = true,
      model = nil, -- nil → the CLI's default model
      permission_mode = nil, -- nil | 'default' | 'acceptEdits' | 'plan' | 'dontAsk' | 'bypassPermissions' | 'auto'
    },
    codex = {
      approval_policy = nil, -- nil | 'untrusted' | 'on-request' | 'never'
      auto_rename_model = nil, -- one-shot session-title model; nil → the CLI's default
      cmd = 'codex',
      effort = 'medium', -- 'low'|'medium'|'high'|'xhigh'|'max'|'auto'
      extra_args = {}, -- appended to `codex app-server`
      model = nil, -- nil → the CLI's default model
      sandbox = nil, -- nil | 'read-only' | 'workspace-write' | 'danger-full-access'
    },
    gemini = {
      -- Any Agent Client Protocol agent. Default: Antigravity CLI on a Google
      -- sign-in. Fallback, Gemini CLI on an API key from 1Password:
      -- cmd = 'op-agent', args = { 'GEMINI_API_KEY', '--', 'gemini', '--acp' },
      -- env = { GEMINI_CLI_HOME = vim.fn.expand('~/.local/share/gemini-cli/home') },
      -- model = 'gemini-4-neon'.
      cmd = 'agy',
      args = { 'acp' },
      env = {}, -- merged over Neovim's environment
      -- Set over ACP after session/new. agy slugs carry the effort level
      -- (-low/-medium/-high/-xhigh), which /effort switches.
      model = 'gemini-4-neon-high',
      approval_mode = 'default', -- a cc.nvim mode name, or an ACP mode id (agy: default | accept-edits | auto | plan)
    },
  },

  remote_control = {
    stderr_notice = true, -- route CLI stderr lines to the output buffer; false uses WARN popups
    stderr_notice_format = 'claude: %s', -- stderr line, prefix intact
    content_block_format = '[%s]', -- non-text prompt attachment type
    notice_format = 'Remote Control: %s', -- session_url
    disabled_notice = 'Remote Control disabled',
    resync_notice = 'Remote Control: re-creating the claude.ai session so history syncs',
    error_format = 'Remote Control failed: %s', -- CLI error text for a refused request
    -- bridge_state failed/policy_disabled detail. The CLI does not retry a
    -- dead bridge; only a fresh enable brings it back.
    failed_format = 'Remote Control failed: %s (:CcRemote to retry)',
    interrupted_notice = 'Interrupted remotely', -- turn aborted from claude.ai
    rename_error_format = 'Rename failed: %s', -- rename_session control error
    -- 'auto' re-enables the bridge on :CcResume when the resumed transcript's
    -- last bridge binding is non-empty (the session exited with Remote
    -- Control on). 'off' never enables on resume unless :CcResume is given
    -- `remote[=name]`.
    resume = 'off', -- 'off' | 'auto'
  },

  -- Before resuming a Claude session, look for a live `claude` process that
  -- already holds it (<CLAUDE_CONFIG_DIR or ~/.claude>/sessions/<pid>.json
  -- with a running pid). If one does, ask before starting a second copy;
  -- :CcHistory marks such entries with picker_marker ('' hides the mark).
  resume_guard = {
    enabled = true,
    picker_marker = '●',
  },

  show_thinking = true,

  show_turn_cost = true,

  -- Set to false to suppress the new-session splash.
  splash = true,

  -- When a turn ends while the output window is tailing, move the cursor to
  -- the first line of the turn's last agent message and scroll it to the top
  -- of the window. Tailing then stops until you return to the last line.
  jump_to_last_message_on_turn_end = true,

  -- Streaming output is coalesced to one buffer update per interval. Markdown
  -- highlighting is throttled independently because reparsing a growing prose
  -- block is substantially more expensive than appending its text.
  streaming = {
    render_interval_ms = 33, -- 10–1000ms; default is ~30 FPS
    markdown_hz = 5, -- 0.5–60Hz; negative = highlight only at block completion
  },

  statusline = {
    -- nil derives from the model ([1m] → 1,000,000; otherwise 200,000).
    context_window = nil,
    enabled = true,
    format = nil, -- function(state) -> Neovim statusline string
    -- Highest priority first. The default formatter drops lower-priority
    -- components as the output window narrows.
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
    model_icons = {
      -- Set claude/codex to a string (or '' to hide) to override the
      -- provider-aware defaults.
      use_nerdfont = nil,
    },
    tokens_icon = 'τ',
  },

  -- function(count) -> string: label of the header folding a turn's tool
  -- calls, after its icon (tool_icons.icons.ToolGroup).
  -- nil → 'Work: N tool calls'.
  tool_group_format = nil,

  tool_icons = {
    default = nil,
    icons = {},
    use_nerdfont = nil,
  },

  -- function(tool_name, input) -> string | nil
  tool_input_format = nil,

  -- function(result) -> string | nil
  turn_cost_format = nil,

  wrap = {
    output = true,
    prompt = true,
  },
}

M.options = vim.deepcopy(defaults)

local function finite_number(value)
  return type(value) == 'number'
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function warn_invalid(path, value, fallback, expected)
  vim.notify(
    string.format(
      'cc.nvim: invalid %s=%s; expected %s. Using default %s.',
      path, vim.inspect(value), expected, tostring(fallback)
    ),
    vim.log.levels.WARN
  )
end

local function validate_streaming_options()
  local streaming = M.options.streaming
  if type(streaming) ~= 'table' then
    warn_invalid('streaming', streaming, vim.inspect(defaults.streaming), 'a table')
    M.options.streaming = vim.deepcopy(defaults.streaming)
    return
  end

  local render_ms = streaming.render_interval_ms
  if not finite_number(render_ms) or render_ms < 10 or render_ms > 1000 then
    warn_invalid(
      'streaming.render_interval_ms',
      render_ms,
      defaults.streaming.render_interval_ms,
      'a finite number from 10 to 1000'
    )
    streaming.render_interval_ms = defaults.streaming.render_interval_ms
  else
    streaming.render_interval_ms = math.floor(render_ms + 0.5)
  end

  local markdown_hz = streaming.markdown_hz
  local valid_markdown_hz = finite_number(markdown_hz)
    and (markdown_hz < 0 or (markdown_hz >= 0.5 and markdown_hz <= 60))
  if not valid_markdown_hz then
    warn_invalid(
      'streaming.markdown_hz',
      markdown_hz,
      defaults.streaming.markdown_hz,
      'a negative number, or a finite number from 0.5 to 60'
    )
    streaming.markdown_hz = defaults.streaming.markdown_hz
  end
end

local STATUSLINE_COMPONENTS = {
  activity = true,
  effort = true,
  git = true,
  mode = true,
  model = true,
  remote_control = true,
  session_name = true,
  tokens = true,
}

local function valid_statusline_priorities(priorities)
  if type(priorities) ~= 'table' then return false end

  local seen = {}
  local count = 0
  for key, component in pairs(priorities) do
    if type(key) ~= 'number' or key < 1 or key % 1 ~= 0 then return false end
    if not STATUSLINE_COMPONENTS[component] or seen[component] then return false end
    seen[component] = true
    count = count + 1
  end

  if count ~= #defaults.statusline.priorities then return false end
  for index = 1, count do
    if priorities[index] == nil then return false end
  end
  return true
end

local function validate_statusline_options()
  local statusline = M.options.statusline
  if type(statusline) ~= 'table' then return end
  if valid_statusline_priorities(statusline.priorities) then return end

  warn_invalid(
    'statusline.priorities',
    statusline.priorities,
    vim.inspect(defaults.statusline.priorities),
    'a list containing each statusline component exactly once'
  )
  statusline.priorities = vim.deepcopy(defaults.statusline.priorities)
end

local function validate_remote_control_options()
  local remote_control = M.options.remote_control
  if type(remote_control) ~= 'table' then return end
  local resume = remote_control.resume
  if resume == 'off' or resume == 'auto' then return end
  warn_invalid('remote_control.resume', resume, defaults.remote_control.resume,
    "'off' or 'auto'")
  remote_control.resume = defaults.remote_control.resume
end

local REMOVED_CLAUDE_KEYS = {
  'claude_cmd',
  'extra_args',
  'model',
  'permission_mode',
}

---@param opts table?
function M.setup(opts)
  M.options = vim.tbl_deep_extend('force', vim.deepcopy(defaults), opts or {})
  validate_streaming_options()
  validate_statusline_options()
  validate_remote_control_options()
  -- These former top-level Claude settings are intentionally unsupported.
  -- Drop them even if an old setup table still supplies them so no caller
  -- can accidentally observe or revive the compatibility path.
  for _, key in ipairs(REMOVED_CLAUDE_KEYS) do
    M.options[key] = nil
  end
  -- Re-apply highlight defaults so config.highlights overrides from setup()
  -- take effect (plugin/cc.lua ran set_defaults before setup was called).
  pcall(require('cc.highlight').set_defaults)
end

return M
