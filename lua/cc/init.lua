-- cc.nvim: agent CLI chat for Neovim.
-- Spawns the configured provider CLI (`claude` stream-json or `codex
-- app-server`) and renders its stream into buffers. Supports multiple
-- simultaneous sessions, each with its own buffers.

local Config = require('cc.config')
local Session = require('cc.session')
local Output = require('cc.output')
local Prompt = require('cc.prompt')
local Providers = require('cc.providers')

local M = {}

M.VERSION = '0.12.0'

-- ---------------------------------------------------------------------------
-- Instance management
-- ---------------------------------------------------------------------------

---@class cc.Instance
---@field session cc.Session?
---@field provider table? provider instance (cc.ClaudeProvider | cc.CodexProvider)
---@field process table? transport surface (is_alive/close/start_dump/stop_dump); the cc.Process for claude, the provider itself for codex
---@field output cc.Output?
---@field prompt cc.Prompt?
---@field output_winid integer?
---@field prompt_winid integer?
---@field output_seen_at integer? epoch-ms timestamp when the user last viewed this instance
---@field last_session_id string?
---@field last_plan_file string?
---@field session_name string? session title (set via /rename, `remote=<name>`, or auto-rename)
---@field pending_session_name string? rename requested before transcript exists; flushed by `_flush_pending_rename`
---@field cwd string working directory captured when the instance was created
---@field awaiting_input boolean? true while provider UI is waiting for a user response
---@field blocked table? a prompt that timed out unanswered; cleared by the next user turn
---@field untrusted { root: string, fix: string, line: string }? the CLI ignored this workspace's .claude settings
---@field permission_winid integer? floating window of the open permission prompt, if any; set/cleared by cc.permission_prompt
---@field pending_permissions table<string|number, cc.PendingPermission>?
---@field permission_remote_enabling boolean? suppress duplicate enables before acknowledgement
---@field awaiting_permission boolean?
---@field queued_prompts string[]? prompts held by `_submit_when_idle` until the current turn ends
---@field saved_output_view table? output winsaveview snapshot from the last close, restored on reopen
---@field saved_output_following_tail boolean? whether the output cursor was on the tail at the last close; reopen re-pins to the new tail instead of restoring saved_output_view
---@field saved_prompt_view table? prompt winsaveview snapshot from the last close, restored on reopen
---@field last_focus 'prompt'|'output'? which cc buffer the user was last in; restored on reopen
---@field focus_transit table<'prompt'|'output', boolean>? cc buffers entered this tick; leaving one before the tick ends is a pass-through, not a focus
---@field user_fold_level integer? user's chosen foldlevel from the last close, restored on reopen
---@field auto_rename_in_flight boolean? true while the auto-rename subprocess is running
---@field auto_rename_handle userdata? libuv handle of the active auto-rename subprocess
---@field transient_rename_active boolean? true when pending_session_name holds a display-only placeholder that must not be persisted
---@field last_emitted_name string? name carried by the last `User CcRenamed` (see cc.name_events)
---@field last_emitted_name_transient boolean? whether that name was the auto-rename placeholder

local instances = {} -- keyed by output bufnr
local next_instance_id = 1
---@type boolean|string?
local pending_remote

-- Kill claude subprocesses on exit so shada writes complete (avoids E138 .shada.tmp.* orphans).
vim.api.nvim_create_autocmd('VimLeavePre', {
  group = vim.api.nvim_create_augroup('cc.shutdown', { clear = true }),
  callback = function()
    for _, inst in pairs(instances) do
      -- Best effort: subscribers forwarding this to another Neovim may not
      -- get it out before exit.
      require('cc.state_events').closed(inst)
      if inst then require('cc.permission_prompt').close_pending(inst) end
      if inst and inst.process then
        pcall(function() inst.process:close() end)
      end
    end
  end,
})

--- Find the instance that owns the given buffer (output or prompt).
---@param bufnr integer
---@return cc.Instance?
local function find_instance(bufnr)
  if instances[bufnr] then return instances[bufnr] end
  for _, inst in pairs(instances) do
    if inst.prompt and inst.prompt.bufnr == bufnr then return inst end
  end
  return nil
end

--- Find the instance for the currently active buffer.
---@return cc.Instance?
local function get_current_instance()
  return find_instance(vim.api.nvim_get_current_buf())
end

--- Public: find instance by buffer number (for integrations like cmp_source).
M.find_instance = find_instance

-- ---------------------------------------------------------------------------
-- Public: configure the plugin.
-- ---------------------------------------------------------------------------
function M.setup(opts)
  Config.setup(opts)
end

-- ---------------------------------------------------------------------------
-- Buffer-local keymaps (scoped per-instance via closure)
-- ---------------------------------------------------------------------------

local function setup_prompt_keymaps(inst)
  local bufnr = inst.prompt.bufnr
  local keys = Config.options.keymaps
  vim.keymap.set('n', keys.submit, function() M.submit() end,
    { buffer = bufnr, silent = true, desc = 'cc.nvim: submit prompt' })
  if keys.submit_keypad then
    vim.keymap.set('n', keys.submit_keypad, function() M.submit() end,
      { buffer = bufnr, silent = true, desc = 'cc.nvim: submit prompt' })
  end
  vim.keymap.set({ 'n', 'i' }, keys.interrupt, function() M.stop() end,
    { buffer = bufnr, silent = true, desc = 'cc.nvim: interrupt' })
  vim.keymap.set('n', keys.clear_prompt, function()
    inst.prompt:clear()
    require('cc.autosize').reset(inst)
  end, { buffer = bufnr, silent = true, desc = 'cc.nvim: clear prompt' })
  vim.keymap.set('n', keys.goto_output, function()
    if inst.output_winid and vim.api.nvim_win_is_valid(inst.output_winid) then
      vim.api.nvim_set_current_win(inst.output_winid)
    end
  end, { buffer = bufnr, silent = true, desc = 'cc.nvim: goto output' })
  if keys.cycle_permission_mode then
    vim.keymap.set({ 'n', 'i' }, keys.cycle_permission_mode,
      function() M.cycle_permission_mode() end,
      { buffer = bufnr, silent = true, desc = 'cc.nvim: cycle permission mode' })
  end
end

local function setup_output_keymaps(inst)
  local bufnr = inst.output.bufnr
  local keys = Config.options.keymaps
  vim.keymap.set('n', keys.goto_prompt, function()
    if inst.prompt_winid and vim.api.nvim_win_is_valid(inst.prompt_winid) then
      vim.api.nvim_set_current_win(inst.prompt_winid)
      vim.cmd('startinsert')
    end
  end, { buffer = bufnr, silent = true, desc = 'cc.nvim: goto prompt' })
  -- Reopening a session can land focus in the output rather than the prompt
  -- (see last_focus), and the builtin `go` would jump to byte 1 there.
  vim.keymap.set('n', keys.goto_output, '<Nop>',
    { buffer = bufnr, silent = true, desc = 'cc.nvim: goto output' })
  if keys.cycle_permission_mode then
    vim.keymap.set('n', keys.cycle_permission_mode,
      function() M.cycle_permission_mode() end,
      { buffer = bufnr, silent = true, desc = 'cc.nvim: cycle permission mode' })
  end
end

-- ---------------------------------------------------------------------------
-- Buffer sidebar integration autocmds (scoped per-instance)
-- ---------------------------------------------------------------------------

-- Record the last-focused cc buffer so reopen can restore the user's window
-- choice. BufLeave fires when leaving the buffer (including hops between
-- output and prompt), so the value reflects the last position before the
-- user navigates away from cc entirely. BufEnter would be wrong: it fires
-- on output during the :bprev-back path (before BufWinEnter recreates the
-- prompt companion) and would always clobber a prior 'prompt' value.
--
-- A buffer entered and left within one tick was passed through, not
-- focused: a buffer-list sidebar does nvim_set_current_win(output_win) then
-- nvim_set_current_buf(file) in one callback, because it skips the unlisted
-- prompt window. Recording that leave would overwrite a 'prompt' value the
-- user set a moment earlier.
local function setup_focus_tracking(inst, group)
  inst.focus_transit = {}
  local function track(bufnr, which)
    local function enter()
      if inst.focus_transit[which] then return end
      inst.focus_transit[which] = true
      vim.schedule(function() inst.focus_transit[which] = nil end)
    end
    -- BufEnter, not WinEnter: `:vnew` from the prompt splits (WinEnter on the
    -- prompt in the new window) and swaps in a new buffer in one command,
    -- and that is a real departure from the prompt, not a pass-through.
    vim.api.nvim_create_autocmd('BufEnter', {
      group = group,
      buffer = bufnr,
      callback = enter,
    })
    vim.api.nvim_create_autocmd('BufLeave', {
      group = group,
      buffer = bufnr,
      callback = function()
        if not inst.focus_transit[which] then inst.last_focus = which end
      end,
    })
  end
  track(inst.output.bufnr, 'output')
  track(inst.prompt.bufnr, 'prompt')
end

local function setup_buffer_autocmds(inst)
  local output_bufnr = inst.output.bufnr
  local prompt_bufnr = inst.prompt.bufnr
  local group = vim.api.nvim_create_augroup('cc.buffer_integration.' .. output_bufnr, { clear = true })
  require('cc.seen').attach(inst)
  setup_focus_tracking(inst, group)

  -- Snapshot both windows' views synchronously while their buffers are still
  -- visible in their respective windows. Either BufWinLeave handler may see
  -- only one of the two buffers still in place (depending on which
  -- nvim_set_current_buf / :edit fired first), so each handler captures
  -- whichever views it can — saved_output_view and saved_prompt_view are
  -- restored together on reopen.
  local function snapshot_views()
    if inst.output_winid and vim.api.nvim_win_is_valid(inst.output_winid)
        and vim.api.nvim_win_get_buf(inst.output_winid) == output_bufnr then
      local ok, view = pcall(vim.api.nvim_win_call, inst.output_winid, vim.fn.winsaveview)
      if ok then
        inst.saved_output_view = view
        -- Was the user following the tail (cursor on/after the last line)?
        -- If so, reopen must re-pin to the *new* tail rather than restore this
        -- now-stale view: an agent turn that keeps streaming while the layout
        -- is collapsed grows the buffer past the saved cursor line, and
        -- restoring it verbatim would freeze the window above the live tail.
        local line_count = vim.api.nvim_buf_line_count(output_bufnr)
        inst.saved_output_following_tail = view.lnum >= line_count
      end
    end
    if inst.prompt_winid and vim.api.nvim_win_is_valid(inst.prompt_winid)
        and vim.api.nvim_win_get_buf(inst.prompt_winid) == prompt_bufnr then
      local ok, view = pcall(vim.api.nvim_win_call, inst.prompt_winid, vim.fn.winsaveview)
      if ok then inst.saved_prompt_view = view end
    end
  end

  -- When output leaves a window, close the prompt companion (unless moving to prompt).
  vim.api.nvim_create_autocmd('BufWinLeave', {
    group = group,
    buffer = output_bufnr,
    callback = function()
      snapshot_views()
      vim.schedule(function()
        local cur_buf = vim.api.nvim_get_current_buf()
        if cur_buf == prompt_bufnr then return end
        if inst.prompt_winid and vim.api.nvim_win_is_valid(inst.prompt_winid) then
          if vim.api.nvim_win_get_buf(inst.prompt_winid) == prompt_bufnr then
            vim.api.nvim_win_close(inst.prompt_winid, true)
          end
        end
        inst.prompt_winid = nil
        inst.output_winid = nil
      end)
    end,
  })

  -- When prompt leaves a window, close the output companion (unless moving to output).
  vim.api.nvim_create_autocmd('BufWinLeave', {
    group = group,
    buffer = prompt_bufnr,
    callback = function()
      snapshot_views()
      vim.schedule(function()
        local cur_buf = vim.api.nvim_get_current_buf()
        if cur_buf == output_bufnr then return end
        if inst.output_winid and vim.api.nvim_win_is_valid(inst.output_winid) then
          if vim.api.nvim_win_get_buf(inst.output_winid) == output_bufnr then
            vim.api.nvim_win_close(inst.output_winid, true)
          end
        end
        inst.prompt_winid = nil
        inst.output_winid = nil
      end)
    end,
  })

  -- Re-pin to the tail when the user was following it on leave (the saved
  -- view points at a now-stale line if the buffer grew while the layout was
  -- collapsed); otherwise restore their exact scroll position, or the last
  -- agent message a turn-end jump wrote there while the output was hidden.
  local function restore_output_view(winid, saved_view, following_tail)
    pcall(vim.api.nvim_win_call, winid, function()
      if saved_view and not following_tail then
        vim.fn.winrestview(saved_view)
      else
        local last = vim.api.nvim_buf_line_count(output_bufnr)
        vim.api.nvim_win_set_cursor(winid, { last, 0 })
        vim.cmd('normal! zb')
      end
    end)
  end

  -- When output enters a window, recreate the prompt companion below.
  vim.api.nvim_create_autocmd('BufWinEnter', {
    group = group,
    buffer = output_bufnr,
    callback = function()
      -- Apply a snapshotted view now, before the first redraw, so the window
      -- never shows the cursor position Neovim remembered for the buffer and
      -- then moves. The layout pass below restores it again after the split.
      if inst.saved_output_view then
        local winid = vim.api.nvim_get_current_win()
        if vim.api.nvim_win_get_buf(winid) ~= output_bufnr then
          winid = vim.fn.bufwinid(output_bufnr)
        end
        if winid > 0 then
          restore_output_view(winid, inst.saved_output_view, inst.saved_output_following_tail)
        end
      end
      vim.schedule(function()
        if not vim.api.nvim_buf_is_valid(prompt_bufnr) then return end
        -- Fixture-loaded sessions have no process; gate only on liveness for
        -- real sessions so the prompt companion still reopens for fixtures.
        if not inst.is_fixture and (not inst.process or not inst.process:is_alive()) then
          return
        end
        if inst.prompt_winid and vim.api.nvim_win_is_valid(inst.prompt_winid) then
          return
        end
        local output_win = nil
        for _, win in ipairs(vim.api.nvim_list_wins()) do
          if vim.api.nvim_win_get_buf(win) == output_bufnr then
            output_win = win
            break
          end
        end
        if not output_win then return end
        -- Capture last_focus before any layout work: the steps below
        -- (split + nvim_set_current_buf(prompt) + nvim_set_current_win(output))
        -- fire BufLeave on cc-nvim-output as a side effect (the split enters
        -- output without a BufEnter, so it is not a transit), which would
        -- overwrite inst.last_focus to 'output' regardless of where the
        -- user actually was.
        local saved_last_focus = inst.last_focus
        inst.output_winid = output_win
        inst.output:set_window(output_win)
        vim.api.nvim_set_current_win(output_win)
        vim.cmd('belowright split')
        vim.api.nvim_set_current_buf(prompt_bufnr)
        inst.prompt_winid = vim.api.nvim_get_current_win()
        inst.prompt:set_window(inst.prompt_winid)
        vim.api.nvim_win_set_height(inst.prompt_winid,
          inst.expected_prompt_height or Config.options.prompt_height)
        require('cc.statusline').attach(inst, output_win)
        -- If the user was last focused on the prompt window, leave focus
        -- there. Default (saved_last_focus nil or 'output') hops back to output.
        if saved_last_focus ~= 'prompt'
            and inst.output_winid
            and vim.api.nvim_win_is_valid(inst.output_winid) then
          vim.api.nvim_set_current_win(inst.output_winid)
        end
        -- New windows on an existing buffer start with cursor at line 1.
        -- Restore the prior views (if snapshotted) so output's scroll and a
        -- half-typed prompt's cursor/scroll survive close/reopen. If output
        -- has no snapshot (first display), anchor it to the last line so
        -- fresh sessions show the most recent content. Schedule so the fix
        -- runs after layout settles (split + resize + nested BufWinEnter
        -- autocmds all complete first).
        local output_winid = inst.output_winid
        local prompt_winid = inst.prompt_winid
        local saved_output_view = inst.saved_output_view
        local saved_output_following_tail = inst.saved_output_following_tail
        local saved_prompt_view = inst.saved_prompt_view
        inst.saved_output_view = nil
        inst.saved_output_following_tail = nil
        inst.saved_prompt_view = nil
        vim.schedule(function()
          if output_winid and vim.api.nvim_win_is_valid(output_winid)
              and vim.api.nvim_win_get_buf(output_winid) == output_bufnr then
            restore_output_view(output_winid, saved_output_view, saved_output_following_tail)
          end
          if saved_prompt_view and prompt_winid and vim.api.nvim_win_is_valid(prompt_winid)
              and vim.api.nvim_win_get_buf(prompt_winid) == prompt_bufnr then
            pcall(vim.api.nvim_win_call, prompt_winid, function()
              vim.fn.winrestview(saved_prompt_view)
            end)
          end
        end)
      end)
    end,
  })
end

-- ---------------------------------------------------------------------------
-- Instance creation + teardown
-- ---------------------------------------------------------------------------

--- Before showing a cc buffer in the current window, leave it if 'winfixbuf'
--- pins its buffer (e.g. a buffer-list sidebar): go to the previous window,
--- else any other non-float window that isn't pinned, else split one off
--- (splits don't inherit 'winfixbuf').
local function leave_fixed_window()
  if not vim.wo.winfixbuf then return end
  local function usable(win)
    return vim.api.nvim_win_is_valid(win) and not vim.wo[win].winfixbuf
      and vim.api.nvim_win_get_config(win).relative == ''
  end
  local candidates = {}
  local alt = vim.fn.winnr('#')
  if alt > 0 then candidates[1] = vim.fn.win_getid(alt) end
  vim.list_extend(candidates, vim.api.nvim_tabpage_list_wins(0))
  for _, win in ipairs(candidates) do
    if usable(win) then
      vim.api.nvim_set_current_win(win)
      return
    end
  end
  vim.cmd('botright vsplit')
end

--- Create a new instance with layout: output above (primary), prompt below (companion).
--- With `focus = false` the buffers are created and registered but no window
--- is touched: the output stays a hidden listed buffer until the user (or
--- `focus_instance`) opens it, at which point the output's BufWinEnter
--- autocmd builds the prompt companion exactly as it does for a reopened
--- session.
---@param opts { reuse_prompt_winid: integer?, reuse_output_winid: integer?, cwd: string?, focus: boolean? }?
---@return cc.Instance
local function create_instance(opts)
  opts = opts or {}
  local focus = opts.focus ~= false
  local id = next_instance_id
  next_instance_id = next_instance_id + 1

  local output_name = id == 1 and 'cc-nvim-output' or ('cc-nvim-output-' .. id)
  local prompt_name = id == 1 and 'cc-nvim-prompt' or ('cc-nvim-prompt-' .. id)

  local inst = {
    session = Session.new(),
    provider = nil,
    process = nil,
    output = nil,
    prompt = nil,
    output_winid = nil,
    prompt_winid = nil,
    last_session_id = nil,
    last_plan_file = nil,
    session_name = nil,
    pending_session_name = nil,
    cwd = opts.cwd or vim.fn.getcwd(),
    awaiting_input = false,
    awaiting_permission = false,
    autosize_disabled = false,
    expected_prompt_height = Config.options.prompt_height,
  }

  -- Snapshot the user's window-local option defaults BEFORE any cc
  -- autocmd fires. The output buffer's BufWinEnter (triggered by the
  -- nvim_set_current_buf below) sets cc's overrides, which for some
  -- "g+l" options like 'number' clobbers vim.go too — so reading defaults
  -- after that point doesn't recover the user's intent. The prompt uses
  -- these as a restore baseline on BufWinLeave because the :split below
  -- makes it inherit cc's overrides from output.
  inst.user_winopts = (function()
    local source = vim.api.nvim_get_current_win()
    if not vim.api.nvim_win_is_valid(source) then return {} end
    local names = {
      'foldmethod', 'foldexpr', 'foldenable', 'foldtext', 'foldlevel',
      'fillchars', 'winhighlight',
      'number', 'relativenumber', 'signcolumn', 'wrap',
      'cursorline', 'cursorlineopt',
    }
    local snap = {}
    for _, n in ipairs(names) do snap[n] = vim.wo[source][n] end
    return snap
  end)()

  inst.output = Output.new(inst.session, output_name)
  inst.prompt = Prompt.new(prompt_name)

  local output_buf = inst.output:ensure_buffer()
  local prompt_buf = inst.prompt:ensure_buffer()

  -- Register the instance before laying out windows. Prompt's BufWinEnter
  -- (fired once the buffer is shown below) needs to look up inst via
  -- find_instance to read inst.user_winopts as its restore baseline.
  instances[output_buf] = inst

  local reuse_prompt = opts.reuse_prompt_winid
  local reuse_output = opts.reuse_output_winid
  if reuse_prompt and not vim.api.nvim_win_is_valid(reuse_prompt) then reuse_prompt = nil end
  if reuse_output and not vim.api.nvim_win_is_valid(reuse_output) then reuse_output = nil end

  if not focus then
    -- Background instance: no windows, no focus change, no insert mode.
  elseif reuse_prompt and reuse_output then
    -- Reuse existing windows: swap new buffers into place.
    vim.api.nvim_win_set_buf(reuse_output, output_buf)
    inst.output_winid = reuse_output
    inst.output:set_window(reuse_output)

    vim.api.nvim_win_set_buf(reuse_prompt, prompt_buf)
    inst.prompt_winid = reuse_prompt
    inst.prompt:set_window(reuse_prompt)

    vim.api.nvim_set_current_win(reuse_prompt)
    vim.api.nvim_win_set_height(reuse_prompt, Config.options.prompt_height)
  else
    -- Stage prompt in the user's current window first, then split aboveleft
    -- to create the output window above. Output ends up in the freshly-
    -- created window; prompt sits in the original window. Both buffers
    -- source their winopts restore baseline from inst.user_winopts because
    -- by the time their BufWinEnter handlers fire, both windows have
    -- already inherited cc's overrides (prompt directly via its own
    -- BufWinEnter, output indirectly via :split inheritance).
    leave_fixed_window()
    vim.api.nvim_set_current_buf(prompt_buf)
    inst.prompt_winid = vim.api.nvim_get_current_win()
    inst.prompt:set_window(inst.prompt_winid)

    vim.cmd('aboveleft split')
    vim.api.nvim_set_current_buf(output_buf)
    inst.output_winid = vim.api.nvim_get_current_win()
    inst.output:set_window(inst.output_winid)

    -- Return focus to prompt and resize it.
    vim.api.nvim_set_current_win(inst.prompt_winid)
    vim.api.nvim_win_set_height(inst.prompt_winid, Config.options.prompt_height)

    -- Start in insert mode in prompt buffer for immediate typing.
    vim.cmd('startinsert')
  end

  setup_prompt_keymaps(inst)
  setup_output_keymaps(inst)

  -- Set up autocmds after layout to avoid double-trigger from initial BufWinEnter.
  setup_buffer_autocmds(inst)
  require('cc.autosize').attach(inst)
  require('cc.placeholder').attach(inst.prompt.bufnr)

  -- Attach cc statusline to the output window so it renders at the output's
  -- own bottom edge. Requires laststatus=2 (set by attach).
  if inst.output_winid then
    require('cc.statusline').attach(inst, inst.output_winid)
  end

  -- When opening a new instance while the user was focused in a prior
  -- instance's output window, that output's BufWinLeave autocmd schedules
  -- closing the old prompt window. With equalalways on (default), that
  -- close redistributes space and clobbers our prompt_height, and can
  -- leave the new output window's topline in a state where the last
  -- line shows at the top. Schedule a fixup that runs AFTER the pending
  -- close so our layout wins.
  local prompt_winid = inst.prompt_winid
  local output_winid = inst.output_winid
  local output_bufnr = inst.output.bufnr
  vim.schedule(function()
    if prompt_winid and vim.api.nvim_win_is_valid(prompt_winid) then
      pcall(vim.api.nvim_win_set_height, prompt_winid, Config.options.prompt_height)
    end
    if output_winid and vim.api.nvim_win_is_valid(output_winid)
        and vim.api.nvim_win_get_buf(output_winid) == output_bufnr then
      pcall(vim.api.nvim_win_call, output_winid, function()
        local last = vim.api.nvim_buf_line_count(output_bufnr)
        pcall(vim.api.nvim_win_set_cursor, output_winid, { last, 0 })
        pcall(vim.cmd, 'normal! zb')
      end)
    end
  end)

  return inst
end

--- Tear down an instance's process and buffer state, but leave its windows open
--- so a replacement instance can swap its new buffers into the same layout.
--- Wipes the old buffers so a renamed output buffer (e.g. `cc-foo`) does not
--- linger and block a future :CcResume of the same session from claiming
--- that name (E95: buffer with this name already exists).
---@param inst cc.Instance
local function teardown_instance_keep_windows(inst)
  -- Last event while the instance can still be identified.
  require('cc.state_events').closed(inst)
  require('cc.permission_prompt').close_pending(inst)
  require('cc.statusline_spinner').stop(inst)
  if inst.output and inst.output.bufnr > 0 then
    local sid = inst.session and inst.session.id or nil
    pcall(function() require('cc.peek').teardown(inst.output.bufnr, sid) end)
  end
  if inst.process then
    inst.process:close()
    inst.process = nil
  end
  if inst.output and inst.output.bufnr > 0 then
    pcall(vim.api.nvim_del_augroup_by_name, 'cc.buffer_integration.' .. inst.output.bufnr)
  end
  if inst.prompt and inst.prompt.bufnr > 0 then
    require('cc.autosize').detach(inst.prompt.bufnr)
    require('cc.placeholder').detach(inst.prompt.bufnr)
  end
  if inst.output and inst.output.bufnr > 0 then
    instances[inst.output.bufnr] = nil
    if vim.api.nvim_buf_is_valid(inst.output.bufnr) then
      pcall(vim.api.nvim_buf_delete, inst.output.bufnr, { force = true })
    end
  end
  if inst.prompt and inst.prompt.bufnr and vim.api.nvim_buf_is_valid(inst.prompt.bufnr) then
    pcall(vim.api.nvim_buf_delete, inst.prompt.bufnr, { force = true })
  end
end

--- Tear down an instance: kill process, close windows, wipe buffers, remove from table.
--- Wiping (rather than just unlisting) frees the buffer name so a later
--- :CcResume of a renamed session can rename its new output buffer to the
--- same `cc-<title>` without colliding with the stale buffer.
---@param inst cc.Instance
local function close_instance(inst)
  -- Last event while the instance can still be identified.
  require('cc.state_events').closed(inst)
  require('cc.permission_prompt').close_pending(inst)
  require('cc.statusline_spinner').stop(inst)
  if inst.output and inst.output.bufnr > 0 then
    local sid = inst.session and inst.session.id or nil
    pcall(function() require('cc.peek').teardown(inst.output.bufnr, sid) end)
  end
  if inst.process then
    inst.process:close()
    inst.process = nil
  end
  require('cc.auto_rename').cancel(inst)
  -- Clear per-instance autocmds before closing windows to avoid cascading.
  if inst.output and inst.output.bufnr > 0 then
    pcall(vim.api.nvim_del_augroup_by_name, 'cc.buffer_integration.' .. inst.output.bufnr)
  end
  if inst.prompt and inst.prompt.bufnr > 0 then
    require('cc.autosize').detach(inst.prompt.bufnr)
    require('cc.placeholder').detach(inst.prompt.bufnr)
  end
  if inst.prompt_winid and vim.api.nvim_win_is_valid(inst.prompt_winid) then
    pcall(vim.api.nvim_win_close, inst.prompt_winid, true)
  end
  if inst.output_winid and vim.api.nvim_win_is_valid(inst.output_winid) then
    pcall(vim.api.nvim_win_close, inst.output_winid, true)
  end
  if inst.output and inst.output.bufnr > 0 then
    instances[inst.output.bufnr] = nil
    if vim.api.nvim_buf_is_valid(inst.output.bufnr) then
      pcall(vim.api.nvim_buf_delete, inst.output.bufnr, { force = true })
    end
  end
  if inst.prompt and inst.prompt.bufnr and vim.api.nvim_buf_is_valid(inst.prompt.bufnr) then
    pcall(vim.api.nvim_buf_delete, inst.prompt.bufnr, { force = true })
  end
  inst.output_winid = nil
  inst.prompt_winid = nil
  inst.session = nil
  inst.output = nil
  inst.prompt = nil
  inst.provider = nil
end

-- ---------------------------------------------------------------------------
-- Provider wiring
-- ---------------------------------------------------------------------------

--- Build, wire, and spawn the configured provider for an instance. Shared
--- by open, new_session, and resume so lifecycle handling lives in one place.
---@param inst cc.Instance
---@param opts { resume_id: string?, permission_mode: string?, provider: string?, model: string?, effort: string?, remote: boolean|string? }?
---@return boolean ok
---@return string? err
local function attach_provider(inst, opts)
  opts = opts or {}
  local P, perr
  if opts.provider then
    P, perr = Providers.get(opts.provider)
  else
    P, perr = Providers.current()
  end
  if not P then
    vim.notify('cc.nvim: ' .. tostring(perr), vim.log.levels.ERROR)
    return false, tostring(perr)
  end
  -- The transport this attach installs. Teardown nils or replaces
  -- inst.process before killing it, so an exit seen while inst.process still
  -- holds this transport is one cc.nvim did not ask for.
  local transport
  local provider = P.attach({
    instance = inst,
    session = inst.session,
    output = inst.output,
    resume_id = opts.resume_id,
    permission_mode = opts.permission_mode,
    model = opts.model,
    effort = opts.effort,
    remote = opts.remote,
    cwd = inst.cwd,
    on_session_id = function(id)
      inst.last_session_id = id
      require('cc.statusline').refresh(inst)
    end,
    on_exit = function(code)
      require('cc.permission_prompt').close_pending(inst)
      -- A deliberate close (cc.close, new session, resume) ends in SIGTERM
      -- (143); only warn when the process died on its own.
      if code and code ~= 0 and transport ~= nil and inst.process == transport then
        vim.notify('cc.nvim: ' .. P.name .. ' exited with code ' .. code, vim.log.levels.WARN)
      end
      if inst.output then
        inst.output:render_notice('Session ended')
      end
      if inst.session then
        inst.session.is_streaming = false
        inst.session.turn_active = false
      end
      require('cc.statusline_spinner').stop(inst)
      require('cc.statusline').refresh(inst)
    end,
  })
  inst.provider = provider
  -- Transport surface for callers that talk to inst.process directly
  -- (teardown, :CcDumpNdjson, is_alive checks, VimLeavePre kill).
  inst.process = provider.process or provider
  transport = inst.process

  local ok, err = pcall(function() provider:spawn() end)
  if not ok then
    vim.notify('cc.nvim: ' .. tostring(err), vim.log.levels.ERROR)
    inst.provider = nil
    inst.process = nil
    return false, tostring(err)
  end
  -- `remote=<name>` names the cc.nvim session as well. The rename goes
  -- through the live CLI, so the claude.ai title follows the (deduped)
  -- cc.nvim name and auto-rename sees a named session and stays quiet.
  if type(opts.remote) == 'string' and opts.remote ~= '' then
    M._handle_rename(inst, opts.remote, { silent = true })
  end
  return true
end

-- ---------------------------------------------------------------------------
-- Public API
-- ---------------------------------------------------------------------------

--- Public: returns true if the current buffer belongs to an active session.
function M.is_open()
  local inst = get_current_instance()
  return inst ~= nil and inst.process ~= nil and inst.process:is_alive()
end

---@class cc.OpenOpts
---@field permission_mode string? Claude permission mode for the new session
---@field model string? model name or alias; may also select the provider
---@field effort string? reasoning effort level
---@field remote boolean|string? enable Remote Control (string = claude.ai title, also names the session)
---@field provider 'claude'|'codex'|'gemini'? explicit provider; a model that identifies another provider wins
---@field cwd string? working directory for the session (default: `getcwd()`)
---@field name string? session title, applied through the `/rename` path
---@field prompt string? submitted as the first turn once the provider is spawned
---@field focus boolean? default true; false creates a hidden listed buffer and leaves the current window alone

--- Public: open a new cc.nvim session.
--- Returns the output bufnr (the key `list_instances`, `send_prompt`,
--- `get_last_assistant_message`, and `close` take), or `nil, err`. Errors
--- are also surfaced with `vim.notify` so interactive callers keep the old
--- behavior.
---@param opts cc.OpenOpts?
---@return integer? output_bufnr
---@return string? err
function M.open(opts)
  opts = opts or {}
  local function fail(err, level)
    vim.notify('cc.nvim: ' .. err, level or vim.log.levels.WARN)
    return nil, err
  end
  if opts.effort and not require('cc.effort').is_valid(opts.effort) then
    return fail('invalid effort "' .. tostring(opts.effort) .. '". Use one of: '
      .. table.concat(require('cc.effort').levels(), ', '))
  end
  if opts.provider ~= nil then
    local _, perr = Providers.get(opts.provider)
    if perr then return fail(perr, vim.log.levels.ERROR) end
  end
  if opts.prompt ~= nil and (type(opts.prompt) ~= 'string' or not opts.prompt:match('%S')) then
    return fail('prompt must be a non-empty string')
  end
  local cwd = opts.cwd
  if cwd ~= nil then
    if type(cwd) ~= 'string' or cwd == '' then return fail('cwd must be a non-empty string') end
    cwd = vim.fn.fnamemodify(vim.fn.expand(cwd), ':p'):gsub('(.)/$', '%1')
    if vim.fn.isdirectory(cwd) ~= 1 then return fail('cwd is not a directory: ' .. cwd) end
  end

  local model = opts.model
  local inferred_provider
  if model then
    local resolved, provider, status, suggestions = require('cc.model').resolve(model)
    if status == 'ambiguous' then
      return fail('ambiguous model "' .. tostring(model) .. '". Matches: '
        .. table.concat(suggestions, ', '))
    end
    model = resolved
    inferred_provider = provider
    if (status == 'shorthand' or status == 'fuzzy') and model ~= opts.model then
      vim.notify('cc.nvim: model ' .. opts.model .. ' → ' .. model, vim.log.levels.INFO)
    end
  end

  if opts.remote == nil then
    opts = vim.tbl_extend('force', {}, opts, { remote = pending_remote })
    pending_remote = nil
  end

  local focus = opts.focus ~= false
  local inst = create_instance({ cwd = cwd, focus = focus })
  require('cc.splash').render(inst.output.bufnr)
  local ok, err = attach_provider(inst, {
    permission_mode = opts.permission_mode,
    provider = inferred_provider
      or Providers.infer_from_model(model)
      or opts.provider
      or Providers.current_name(),
    model = model,
    effort = opts.effort,
    remote = opts.remote,
  })
  if not ok then
    -- A visible instance keeps its splash so the user sees the error in
    -- place; a background one has no viewer, so drop it rather than leave
    -- an `exited` entry in the inventory.
    if not focus then close_instance(inst) end
    return nil, err
  end
  -- `remote=<name>` already named the session inside attach_provider.
  if type(opts.name) == 'string' and opts.name:match('%S') and opts.name ~= opts.remote then
    M._handle_rename(inst, opts.name, { silent = true })
  end
  if opts.prompt then
    local sent, serr = M.submit_for(inst, opts.prompt)
    if not sent then
      vim.notify('cc.nvim: initial prompt not sent: ' .. tostring(serr), vim.log.levels.WARN)
    end
  end
  return inst.output.bufnr
end

--- Public: open in plan mode (Claude-only).
function M.plan()
  local P = Providers.current()
  if P and not P.capabilities.plan_mode then
    vim.notify('cc.nvim: plan mode is not supported by the ' .. P.name .. ' provider',
      vim.log.levels.WARN)
    return
  end
  M.open({ permission_mode = 'plan' })
end

--- Public: start a fresh session inside the current windows.
--- Equivalent to :CcClose + :CcNew but preserves the existing window layout.
function M.new_session()
  local inst = get_current_instance()
  if not inst then
    M.open()
    return
  end

  local prompt_winid = inst.prompt_winid
  local output_winid = inst.output_winid

  teardown_instance_keep_windows(inst)

  local new_inst = create_instance({
    reuse_prompt_winid = prompt_winid,
    reuse_output_winid = output_winid,
  })
  require('cc.splash').render(new_inst.output.bufnr)
  attach_provider(new_inst)
end

-- Placeholder shown in the prompt buffer of a fixture-loaded session, also
-- echoed if the user attempts to submit.
local FIXTURE_PLACEHOLDER = 'Viewing static fixture. Prompt submission disabled.'

--- Resolve a fixture name or path to (absolute_path, fixture_type).
--- Bare names search tests/fixtures/{jsonl,ndjson} via &runtimepath.
---@param name_or_path string
---@return string? path
---@return string? ftype 'jsonl' | 'ndjson'
local function resolve_fixture(name_or_path)
  local has_slash = name_or_path:find('/', 1, true) ~= nil
  if has_slash then
    local path = vim.fn.fnamemodify(vim.fn.expand(name_or_path), ':p')
    if path:match('%.jsonl$') then return path, 'jsonl' end
    if path:match('%.ndjson$') then return path, 'ndjson' end
    return path, nil
  end

  local base = name_or_path:gsub('%.jsonl$', ''):gsub('%.ndjson$', '')
  local jsonl = vim.api.nvim_get_runtime_file('tests/fixtures/jsonl/' .. base .. '.jsonl', false)
  local ndjson = vim.api.nvim_get_runtime_file('tests/fixtures/ndjson/' .. base .. '.ndjson', false)

  -- Honor explicit extension; otherwise prefer JSONL (matches `--visual`).
  if name_or_path:match('%.ndjson$') then
    if ndjson[1] then return ndjson[1], 'ndjson' end
  elseif name_or_path:match('%.jsonl$') then
    if jsonl[1] then return jsonl[1], 'jsonl' end
  else
    if jsonl[1] then return jsonl[1], 'jsonl' end
    if ndjson[1] then return ndjson[1], 'ndjson' end
  end
  return nil, nil
end

--- Public: load a test fixture into a fresh cc.nvim session for visual
--- inspection. No `claude` subprocess is spawned; submission is disabled.
---
--- Resolution:
---   * Paths containing `/` are treated as paths and used as-is.
---   * Bare names search `tests/fixtures/jsonl/<name>.jsonl`, then
---     `tests/fixtures/ndjson/<name>.ndjson`, via &runtimepath.
---   * The `.jsonl` / `.ndjson` extension may be included to disambiguate.
---@param name_or_path string
function M.load_fixture(name_or_path)
  if not name_or_path or name_or_path == '' then
    vim.notify('cc.nvim: load_fixture requires a fixture name or path', vim.log.levels.WARN)
    return
  end

  local path, ftype = resolve_fixture(name_or_path)
  if not path or vim.fn.filereadable(path) == 0 then
    vim.notify('cc.nvim: fixture not found: ' .. name_or_path, vim.log.levels.WARN)
    return
  end
  if not ftype then
    vim.notify('cc.nvim: fixture must end in .jsonl or .ndjson', vim.log.levels.WARN)
    return
  end

  local inst = create_instance()
  inst.is_fixture = true
  inst.fixture_path = path

  local fixture_name = vim.fn.fnamemodify(path, ':t:r')
  inst.session_name = fixture_name
  M._apply_session_buf_names(inst, fixture_name)

  require('cc.placeholder').set_text(inst.prompt.bufnr, FIXTURE_PLACEHOLDER)

  if ftype == 'jsonl' then
    local history = require('cc.history')
    local records = history.read_transcript(path)
    for _, rec in ipairs(records) do
      inst.output:render_historical_record(rec)
    end
  else
    inst.router = require('cc.router').new({
      session = inst.session,
      output = inst.output,
      instance = inst,
    })
    local Parser = require('cc.parser')
    local parser = Parser.new()
    local lines = vim.fn.readfile(path)
    for _, line in ipairs(lines) do
      local messages = parser:feed(line .. '\n')
      for _, msg in ipairs(messages) do
        inst.router:dispatch(msg)
      end
    end
  end

  inst.output:render_notice('fixture: ' .. vim.fn.fnamemodify(path, ':t'))
  require('cc.statusline').refresh(inst)
end

--- Public: resume a specific session by id. `provider_name` is supplied by
--- the cross-provider picker; direct callers without it keep using the
--- configured provider for backwards compatibility.
---@param session_id string
---@param provider_name 'claude'|'codex'?
---@param opts { remote: boolean|string? }? remote: enable Remote Control on the resumed session (string = title)
function M.resume(session_id, provider_name, opts)
  opts = opts or {}
  if not session_id or session_id == '' then
    vim.notify('cc.nvim: resume requires a session id', vim.log.levels.WARN)
    return
  end

  local P, perr = Providers.current()
  if provider_name then P, perr = Providers.get(provider_name) end
  if not P then
    vim.notify('cc.nvim: ' .. tostring(perr), vim.log.levels.ERROR)
    return
  end

  local function start()
    local inst = create_instance()
    -- Pre-render transcript so the UI shows past conversation. Claude reads
    -- the local JSONL; Codex replays history from the thread/resume response
    -- once the app-server connects.
    if P.prerender_resume then
      P.prerender_resume(inst, session_id)
    end
    inst.last_session_id = session_id
    attach_provider(inst, { resume_id = session_id, provider = P.name, remote = opts.remote })
  end

  local holder = P.name == 'claude' and Config.options.resume_guard.enabled
    and require('cc.live_sessions').find(session_id)
  if not holder then return start() end

  -- Two processes resuming one id both append to its transcript and split
  -- its state, so never start the second copy without asking.
  local where = require('cc.live_sessions').describe(holder, M._local_pids())
  vim.ui.select({ 'Resume anyway', 'Cancel' }, {
    prompt = 'Session ' .. session_id:sub(1, 8) .. ' is already running (' .. where .. '):',
  }, function(choice)
    if choice == 'Resume anyway' then start() end
  end)
end

--- Pids of the CLI processes this Neovim spawned.
---@return table<integer, boolean>
function M._local_pids()
  local pids = {}
  for _, inst in pairs(instances) do
    local pid = inst.process and inst.process.pid
    if pid then pids[pid] = true end
  end
  return pids
end

--- Public: resume most recent session for the current cwd.
function M.continue_last()
  Providers.list_history({ all = false }, function(entries)
    if #entries == 0 then
      vim.notify('cc.nvim: no prior sessions for this cwd', vim.log.levels.INFO)
      return
    end
    M.resume(entries[1].session_id, entries[1].provider)
  end)
end

--- Public: pick a session to resume.
---@param all_projects boolean? if true, include sessions from other cwds
---@param provider_name 'claude'|'codex'? limit the picker to one provider
---@param resume_opts { remote: boolean|string? }? forwarded to M.resume for the chosen session
function M.history(all_projects, provider_name, resume_opts)
  Providers.list_history({
    all = all_projects or false,
    provider = provider_name,
    cached = true,
  }, function(entries)
    if #entries == 0 then
      local suffix = provider_name and (' for provider ' .. provider_name) or ''
      vim.notify('cc.nvim: no sessions found' .. suffix, vim.log.levels.INFO)
      return
    end
    -- Mark rows held by a live process elsewhere. The marker column only
    -- appears when at least one row needs it.
    local guard = Config.options.resume_guard
    local live, marker, pad = {}, nil, nil
    if guard.enabled and guard.picker_marker and guard.picker_marker ~= '' then
      live = require('cc.live_sessions').scan()
      if next(live) then
        marker = guard.picker_marker .. ' '
        pad = string.rep(' ', vim.fn.strdisplaywidth(marker))
      end
    end
    require('cc.picker').select(entries, {
      prompt = (all_projects and 'Resume session (all projects)' or 'Resume session')
        .. (provider_name and (' — ' .. provider_name) or ''),
      format_item = function(e)
        local line = require('cc.history').format_entry(e, all_projects or false, true)
        if not marker then return line end
        local held = e.provider == 'claude' and live[e.session_id]
        return (held and marker or pad) .. line
      end,
    }, function(choice)
      if choice then M.resume(choice.session_id, choice.provider, resume_opts) end
    end)
  end)
end

--- Public: open the last seen plan_file_path if any; falls back to picker.
function M.plan_show()
  local inst = get_current_instance()
  if inst and inst.last_plan_file and inst.last_plan_file ~= '' then
    vim.cmd('tabedit ' .. vim.fn.fnameescape(inst.last_plan_file))
    return
  end
  -- Fallback: search ~/.claude/plans
  local plans_dir = vim.fn.expand('~/.claude/plans')
  if vim.fn.isdirectory(plans_dir) ~= 1 then
    vim.notify('cc.nvim: no plan file tracked and ~/.claude/plans does not exist', vim.log.levels.WARN)
    return
  end
  local plans = vim.fn.globpath(plans_dir, '*.md', false, true)
  if #plans == 0 then
    vim.notify('cc.nvim: no plan files found', vim.log.levels.INFO)
    return
  end
  vim.ui.select(plans, { prompt = 'Open plan: ' }, function(choice)
    if choice then vim.cmd('tabedit ' .. vim.fn.fnameescape(choice)) end
  end)
end

--- Called by the interactive handlers when we observe a plan_file_path.
---@param path string
---@param output_bufnr integer? buffer number to identify the instance
function M._set_last_plan_file(path, output_bufnr)
  if output_bufnr then
    local inst = find_instance(output_bufnr)
    if inst then inst.last_plan_file = path; return end
  end
  -- Fallback: set on any active instance (backwards compat).
  for _, inst in pairs(instances) do
    inst.last_plan_file = path
    return
  end
end

--- Submit `text` to an instance: liveness and turn guards, client-side slash
--- commands, first-turn auto-rename, user-turn bookkeeping, then the
--- provider send. Shared by the prompt-buffer `submit()` and the external
--- `send_prompt()`. Never touches the prompt buffer; callers own that.
--- Returns true when the text was consumed (forwarded to the agent or
--- handled locally as a slash command), else `false, err`.
---@param inst cc.Instance
---@param text string
---@return boolean ok
---@return string? err
function M.submit_for(inst, text)
  if not inst then return false, 'no cc.nvim instance' end
  if inst.is_fixture then return false, FIXTURE_PLACEHOLDER end
  if not inst.process or not inst.process:is_alive() then
    return false, 'not open. Run :CcNew first.'
  end
  if type(text) ~= 'string' or not text:match('%S') then
    return false, 'prompt must be a non-empty string'
  end
  if inst.session.turn_active or inst.session.is_streaming then
    return false, 'agent turn in progress — wait for it to finish or interrupt first'
  end

  -- Intercept client-side slash commands before forwarding to the agent.
  if M._try_handle_client_command(inst, text) then
    return true
  end

  -- First-turn auto-rename (best-effort, before turns is incremented).
  -- Skipped for providers that don't supply a one-shot naming command.
  local caps = inst.provider and inst.provider.capabilities or {}
  local AutoRename = require('cc.auto_rename')
  if caps.auto_rename ~= false and AutoRename.should_run(inst) then
    AutoRename.start(inst, text)
  end

  require('cc.splash').clear(inst.output.bufnr)
  -- A submit re-pins the output to its tail. Hidden output has no cursor to
  -- move, so clear the scrolled-away flag its last hide or turn-end jump
  -- left; reopening then shows the tail and turn end jumps to the reply.
  inst.output:follow_tail()
  if not inst.output:visible_window() then inst.saved_output_following_tail = true end
  inst.session:add_user_turn(text)
  inst.blocked = nil
  inst.output:render_user_turn(text)
  require('cc.statusline_spinner').sync(inst)
  require('cc.statusline').refresh(inst)

  if inst.provider then
    inst.provider:send(text)
  else
    -- Test stubs register instances with a bare process; keep the legacy
    -- direct-write path working for them.
    local function h(n) return string.format('%0' .. n .. 'x', math.random(0, 16 ^ n - 1)) end
    local uuid = h(8) .. '-' .. h(4) .. '-4' .. h(3) .. '-' .. h(4) .. '-' .. h(8) .. h(4)
    if inst.session then inst.session:note_sent_prompt(uuid) end
    inst.process:write({
      type = 'user',
      uuid = uuid,
      session_id = inst.last_session_id or '',
      message = { role = 'user', content = text },
      parent_tool_use_id = vim.NIL,
    })
  end
  return true
end

--- Submit `text` now, or hold it until the current turn ends (Claude has no
--- mid-turn submit; see submit_for). The router flushes on turn end.
---@param inst cc.Instance
---@param text string
---@return boolean ok
---@return string? err
function M._submit_when_idle(inst, text)
  local session = inst and inst.session
  if session and (session.turn_active or session.is_streaming) then
    inst.queued_prompts = inst.queued_prompts or {}
    table.insert(inst.queued_prompts, text)
    return true
  end
  return M.submit_for(inst, text)
end

--- Submit prompts held by `_submit_when_idle`, joined into one turn.
---@param inst cc.Instance
function M._flush_queued_prompts(inst)
  local queued = inst and inst.queued_prompts
  if not queued or #queued == 0 then return end
  local session = inst.session
  if session and (session.turn_active or session.is_streaming) then return end
  inst.queued_prompts = nil
  local ok, err = M.submit_for(inst, table.concat(queued, '\n\n'))
  if not ok then
    vim.notify('cc.nvim: queued prompt not sent: ' .. tostring(err), vim.log.levels.WARN)
  end
end

--- Public: submit a prompt buffer's content to the agent and clear it.
--- With `bufnr` (output or prompt) the target instance is submitted wherever
--- it is, without notifications; without it, the instance owning the current
--- buffer, with the old notifications. The prompt is cleared only when the
--- text was consumed.
---@param bufnr integer?
---@return boolean ok
---@return string? err
function M.submit(bufnr)
  local inst
  if bufnr ~= nil then
    inst = type(bufnr) == 'number' and find_instance(bufnr) or nil
    if not inst then return false, 'no cc.nvim instance owns buffer ' .. tostring(bufnr) end
  else
    inst = get_current_instance()
  end
  local function fail(err)
    if bufnr == nil then vim.notify(err, vim.log.levels.WARN) end
    return false, err
  end
  if inst and inst.is_fixture then
    return fail(FIXTURE_PLACEHOLDER)
  end
  if not inst or not inst.process or not inst.process:is_alive() then
    return fail('cc.nvim: not open. Run :CcNew first.')
  end
  if not inst.prompt:has_content() then
    return false, 'prompt is empty'
  end
  local ok, err = M.submit_for(inst, inst.prompt:read())
  if not ok then
    return fail('cc.nvim: ' .. tostring(err))
  end
  inst.prompt:clear()
  require('cc.autosize').reset(inst)
  return true
end

--- Public: the prompt bufnr of the instance that owns `bufnr` (output or
--- prompt), so a caller of `open()` can write into the new session's prompt.
---@param bufnr integer output or prompt bufnr
---@return integer? prompt_bufnr
---@return string? err
function M.prompt_bufnr(bufnr)
  local inst = type(bufnr) == 'number' and find_instance(bufnr) or nil
  if not inst or not inst.prompt then
    return nil, 'no cc.nvim instance owns buffer ' .. tostring(bufnr)
  end
  return inst.prompt:ensure_buffer()
end

--- The chat whose prompt window is open in the current tab: the one owning
--- the current buffer first, else the first found among the tab's windows.
---@return cc.Instance?
local function instance_in_view()
  local tab = vim.api.nvim_get_current_tabpage()
  local function shown(inst)
    local win = inst and inst.prompt_winid
    return win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == tab
      and vim.api.nvim_win_get_buf(win) == inst.prompt.bufnr
  end
  local inst = get_current_instance()
  if shown(inst) then return inst end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    inst = find_instance(vim.api.nvim_win_get_buf(win))
    if shown(inst) then return inst end
  end
  return nil
end

--- Public: focus the prompt of the chat in view and start insert mode at
--- the end of its text, as `gp` then `A` would. Jarvis Voice's "dictation"
--- calls it before Wispr pastes. Already in insert mode in that prompt:
--- nothing moves. From normal mode, insert starts once the caller returns
--- (`startinsert!`), so watch InsertEnter. Returns `false, err` when no
--- chat's prompt is open in this tab.
---@return boolean ok
---@return string? err
function M.focus_prompt()
  local inst = instance_in_view()
  if not inst then return false, 'no cc.nvim chat in view' end
  local win = inst.prompt_winid
  local insert = vim.api.nvim_get_mode().mode:sub(1, 1) == 'i'
  if insert and vim.api.nvim_get_current_win() == win then return true end
  vim.api.nvim_set_current_win(win)
  local buf = inst.prompt.bufnr
  local last = vim.api.nvim_buf_line_count(buf)
  local line = vim.api.nvim_buf_get_lines(buf, last - 1, last, false)[1] or ''
  vim.api.nvim_win_set_cursor(win, { last, #line })
  if not insert then vim.cmd('startinsert!') end
  return true
end

--- Public: submit `text` to the instance that owns `bufnr` (output or
--- prompt buffer). Same pipeline as the prompt-buffer submit, including the
--- mid-turn guard. Returns `false, err` for an unknown buffer, a dead
--- process, or an active turn.
---@param bufnr integer output or prompt bufnr
---@param text string
---@return boolean ok
---@return string? err
function M.send_prompt(bufnr, text)
  local inst = type(bufnr) == 'number' and find_instance(bufnr) or nil
  if not inst then
    return false, 'no cc.nvim instance owns buffer ' .. tostring(bufnr)
  end
  return M.submit_for(inst, text)
end

--- Public: plain text of the most recent assistant reply in the instance
--- that owns `bufnr`, for either provider. Only replies received while this
--- Neovim has been running count; transcript history replayed on resume is
--- not included. Returns `nil, err` for an unknown buffer or when no reply
--- has arrived yet.
---@param bufnr integer output or prompt bufnr
---@return string? text
---@return string? err
function M.get_last_assistant_message(bufnr)
  local inst = type(bufnr) == 'number' and find_instance(bufnr) or nil
  if not inst then
    return nil, 'no cc.nvim instance owns buffer ' .. tostring(bufnr)
  end
  local text = inst.session and inst.session.last_assistant_text
    and inst.session:last_assistant_text() or nil
  if not text then return nil, 'no assistant message yet' end
  return text
end

--- Client-side slash command dispatch. Returns true if the text was handled
--- locally (and must not be forwarded to the agent).
---@param inst cc.Instance
---@param text string raw prompt text
---@return boolean handled
function M._try_handle_client_command(inst, text)
  local trimmed = text:match('^%s*(.-)%s*$') or ''
  local cmd, args = trimmed:match('^/([%w_-]+)%s*(.*)$')
  if not cmd then return false end
  if cmd == 'rename' then
    M._handle_rename(inst, args or '')
    return true
  end
  if cmd == 'effort' then
    M._handle_effort(inst, args or '')
    return true
  end
  if cmd == 'model' then
    M._handle_model(inst, args or '')
    return true
  end
  return false
end

--- Set or report the reasoning effort level. Live instances update their
--- provider-scoped setting; without an instance, :CcEffort changes the
--- configured provider's in-memory default for the next session.
---@param inst cc.Instance?
---@param args string raw arguments after `/effort` or `:CcEffort`
function M._handle_effort(inst, args)
  local Effort = require('cc.effort')
  local arg = (args or ''):match('^%s*(.-)%s*$')
  if arg == '' then
    local display, setting, resolved = Effort.get_display(inst)
    local value = resolved and (setting .. ' → ' .. display) or setting
    vim.notify(
      'cc.nvim effort: ' .. value ..
      '  (levels: ' .. table.concat(Effort.levels(), ', ') .. ')',
      vim.log.levels.INFO)
    return
  end
  if not Effort.is_valid(arg) then
    vim.notify(
      'cc.nvim effort: invalid level "' .. arg .. '". ' ..
      'Use one of: ' .. table.concat(Effort.levels(), ', '),
      vim.log.levels.WARN)
    return
  end

  if inst and inst.provider and inst.process and inst.process:is_alive() then
    if not inst.provider.set_effort then
      vim.notify('cc.nvim: runtime effort switching is not supported by this provider',
        vim.log.levels.WARN)
      return
    end
    inst.provider:set_effort(arg, function(ok, err)
      if ok then
        vim.notify('cc.nvim: effort → ' .. arg .. ' (next turn)', vim.log.levels.INFO)
      else
        vim.notify('cc.nvim: failed to set effort: ' .. tostring(err or 'unknown error'),
          vim.log.levels.ERROR)
      end
      require('cc.statusline').refresh(inst)
    end)
    return
  end

  local provider_name = Providers.current_name()
  local providers = Config.options.providers or {}
  providers[provider_name] = providers[provider_name] or {}
  providers[provider_name].effort = arg
  Config.options.providers = providers
  Effort.set(arg)
  vim.notify(
    'cc.nvim: effort set to ' .. arg .. ' (applies to next :CcNew)',
    vim.log.levels.INFO)
end

--- Set or report the model used by the active session.
---@param inst cc.Instance?
---@param args string raw arguments after `/model`
function M._handle_model(inst, args)
  local model = (args or ''):match('^%s*(.-)%s*$')
  if not inst or not inst.provider or not inst.process or not inst.process:is_alive() then
    vim.notify('cc.nvim: model switching requires an active session', vim.log.levels.WARN)
    return
  end
  if model == '' then
    local selected = inst.provider.opts and inst.provider.opts.model
    local actual = inst.session and inst.session.model
    local value = actual or selected or 'unknown'
    if selected and actual and selected ~= actual then
      value = actual .. ' (selected: ' .. selected .. ')'
    end
    vim.notify('cc.nvim model: ' .. value, vim.log.levels.INFO)
    return
  end
  if model:find('%s') then
    vim.notify('cc.nvim: model must be a single model name or alias', vim.log.levels.WARN)
    return
  end
  local requested_model = model
  local resolved, resolved_provider, status, suggestions = require('cc.model').resolve(model)
  if status == 'ambiguous' then
    vim.notify(
      'cc.nvim: ambiguous model "' .. model .. '". Matches: '
      .. table.concat(suggestions, ', '),
      vim.log.levels.WARN)
    return
  end
  model = resolved
  local inferred_provider = resolved_provider or Providers.infer_from_model(model)
  if inferred_provider and inferred_provider ~= inst.provider.name then
    vim.notify(
      'cc.nvim: ' .. model .. ' is a ' .. inferred_provider
      .. ' model; start a new session with :CcNew ' .. model,
      vim.log.levels.WARN)
    return
  end
  if not inst.provider.set_model then
    vim.notify('cc.nvim: runtime model switching is not supported by this provider',
      vim.log.levels.WARN)
    return
  end
  inst.provider:set_model(model, function(ok, err)
    if ok then
      local resolution = model ~= requested_model and (' (from ' .. requested_model .. ')') or ''
      vim.notify(
        'cc.nvim: model → ' .. model .. resolution .. ' (next turn)',
        vim.log.levels.INFO)
    else
      vim.notify('cc.nvim: failed to set model: ' .. tostring(err or 'unknown error'),
        vim.log.levels.ERROR)
    end
    require('cc.statusline').refresh(inst)
  end)
end

--- Public: set or report the reasoning effort level (same as `/effort`).
---@param level string?
function M.effort(level)
  M._handle_effort(get_current_instance(), level or '')
end

--- Public: set or report the active model (same as `/model`).
---@param model string?
function M.model(model)
  M._handle_model(get_current_instance(), model or '')
end

--- Permission modes accepted by `claude --permission-mode` and the
--- `set_permission_mode` control_request. Order matches the picker layout.
M.PERMISSION_MODES = {
  'acceptEdits',
  'auto',
  'bypassPermissions',
  'default',
  'dontAsk',
  'plan',
}

--- One-line summary of a permission mode, from
--- `config.permission_mode_descriptions`. Empty string when unknown.
---@param mode string
---@return string
function M.permission_mode_description(mode)
  local descs = Config.options.permission_mode_descriptions or {}
  local d = descs[mode]
  return type(d) == 'string' and d or ''
end

---@param mode string
---@return boolean
local function is_valid_permission_mode(mode)
  for _, m in ipairs(M.PERMISSION_MODES) do
    if m == mode then return true end
  end
  return false
end

--- True when the active context (live instance, else configured provider)
--- supports Claude permission modes. Notifies with guidance when it doesn't.
---@param inst cc.Instance?
---@return boolean
local function permission_modes_supported(inst)
  local caps
  if inst and inst.provider then
    caps = inst.provider.capabilities
  else
    local P = Providers.current()
    caps = P and P.capabilities
  end
  if caps and caps.permission_modes == false then
    vim.notify(
      'cc.nvim: permission modes are Claude-specific. For codex, configure '
      .. 'providers.codex.approval_policy / providers.codex.sandbox instead.',
      vim.log.levels.WARN)
    return false
  end
  return true
end

--- Apply a permission_mode choice: if an active session is in the current
--- buffer, send a set_permission_mode control_request so the live CLI
--- switches without restart. Otherwise persist on Config.options so the
--- next :Cc / :CcNew picks it up.
---@param mode string
local function apply_permission_mode(mode)
  local inst = get_current_instance()
  if not permission_modes_supported(inst) then return end
  if inst and inst.process and inst.process:is_alive() then
    local request_id
    if inst.provider and inst.provider.set_permission_mode then
      request_id = inst.provider:set_permission_mode(mode)
    elseif inst.process.send_control_set_permission_mode then
      request_id = inst.process:send_control_set_permission_mode(mode)
    end
    if request_id then
      -- The CLI can refuse (e.g. bypassPermissions without
      -- --dangerously-skip-permissions); router surfaces that on the
      -- error control_response.
      vim.notify('cc.nvim: permission_mode → ' .. mode .. ' (requested)',
        vim.log.levels.INFO)
    end
    return
  end
  Config.options.providers.claude.permission_mode = mode
  vim.notify(
    'cc.nvim: permission_mode set to ' .. mode .. ' (applies to next :Cc / :CcNew)',
    vim.log.levels.INFO)
end

--- Public: turn Remote Control on for the live instance owning `bufnr`
--- (output or prompt buffer), named like a manual enable. Returns true when an
--- enable was sent; false when the bridge is already up or starting, the
--- instance is gone, or its provider has no Remote Control.
---@param bufnr integer
---@return boolean
function M.enable_remote(bufnr)
  local inst = find_instance(bufnr)
  if not inst or not inst.process or not inst.process:is_alive() then return false end
  local P = inst.provider
  if not P or not P.set_remote_control then return false end
  local state = inst.session and inst.session.remote_control_state
  if state == 'ready' or state == 'connected' or state == 'reconnecting'
      or inst.permission_remote_enabling then return false end
  inst.permission_remote_enabling = true
  local id = P:set_remote_control(true, M._current_session_name(inst), function()
    inst.permission_remote_enabling = nil
    require('cc.statusline').refresh(inst)
  end)
  if not id then inst.permission_remote_enabling = nil; return false end
  return true
end

--- Public: toggle the live Claude bridge, or arm the next new session.
---@param name string? explicit title shown in claude.ai
function M.remote_control(name)
  local inst = get_current_instance()
  local live = inst and inst.process and inst.process:is_alive()
  local P = live and inst.provider or Providers.current()
  if P and P.capabilities.remote_control == false then
    vim.notify('cc.nvim: remote control is Claude-specific. Use the claude provider.',
      vim.log.levels.WARN)
    return
  end
  if live then
    local state = inst.session and inst.session.remote_control_state
    local enabled = state ~= 'ready' and state ~= 'connected' and state ~= 'reconnecting'
    -- An already-named session hands its name to the bridge so claude.ai
    -- never shows the CLI's generated slug for a session cc.nvim has named.
    if enabled and (not name or name == '') then
      name = M._current_session_name(inst)
    end
    local request_id = inst.provider:set_remote_control(enabled, name, function()
      -- The router renders and notifies failures before invoking this callback.
      require('cc.statusline').refresh(inst)
    end)
    if request_id then
      vim.notify('cc.nvim: remote control → ' .. (enabled and 'enabling' or 'disabling')
        .. ' (requested)', vim.log.levels.INFO)
    end
    return
  end
  if pending_remote ~= nil then
    pending_remote = nil
    vim.notify('cc.nvim: remote control disabled for next :CcNew', vim.log.levels.INFO)
  else
    pending_remote = name and name ~= '' and name or true
    vim.notify('cc.nvim: remote control enabled for next :CcNew', vim.log.levels.INFO)
  end
end

--- Cycle order matches the upstream Claude Code TUI's Shift+Tab handler for
--- non-ant users (`src/utils/permissions/getNextPermissionMode.ts`). Modes
--- outside the cycle (auto / bypassPermissions / dontAsk) drop back to
--- 'default' on the next press — we deliberately do NOT cycle into
--- bypassPermissions because relaxing safety should be explicit.
local CYCLE_NEXT = {
  default = 'acceptEdits',
  acceptEdits = 'plan',
  plan = 'default',
  auto = 'default',
  bypassPermissions = 'default',
  dontAsk = 'default',
}

--- Public: advance the permission mode one step in the Shift+Tab cycle.
--- Reads the current mode from the active session (if any) or
--- `Config.options.providers.claude.permission_mode` (treating nil as
--- 'default'), then
--- applies the next mode via the same path as `set_permission_mode`.
function M.cycle_permission_mode()
  local inst = get_current_instance()
  local current
  if inst and inst.process and inst.process:is_alive() and inst.session then
    current = inst.session.permission_mode or 'default'
  else
    current = Config.options.providers.claude.permission_mode or 'default'
  end
  local next_mode = CYCLE_NEXT[current] or 'default'
  apply_permission_mode(next_mode)
end

--- Public: set the permission mode. Empty/nil opens a picker; a valid mode
--- string applies it directly. Invalid strings warn and change nothing.
---@param mode string?
function M.set_permission_mode(mode)
  local arg = mode and mode:match('^%s*(.-)%s*$') or ''
  if arg == '' then
    local width = 0
    for _, m in ipairs(M.PERMISSION_MODES) do
      width = math.max(width, vim.fn.strdisplaywidth(m))
    end
    vim.ui.select(M.PERMISSION_MODES, {
      prompt = 'Permission mode',
      format_item = function(item)
        local desc = M.permission_mode_description(item)
        if desc == '' then return item end
        local pad = string.rep(' ', width - vim.fn.strdisplaywidth(item))
        return item .. pad .. '  ' .. desc
      end,
    }, function(choice)
      if choice then apply_permission_mode(choice) end
    end)
    return
  end
  if not is_valid_permission_mode(arg) then
    vim.notify(
      'cc.nvim: invalid permission mode "' .. arg .. '". Use one of: ' ..
      table.concat(M.PERMISSION_MODES, ', '),
      vim.log.levels.WARN)
    return
  end
  apply_permission_mode(arg)
end

--- Apply the session-name-derived buffer name to the output buffer. Only
--- the output is `buflisted`, so renaming the prompt (nofile/hide/unlisted)
--- would not surface anywhere. Test stubs may omit `output`, so guard for nil.
---@param inst cc.Instance
---@param name string session title (non-empty)
function M._apply_session_buf_names(inst, name)
  if not name or name == '' then return end
  if inst.output and inst.output.set_buf_name then
    inst.output:set_buf_name('cc-' .. name)
  end
  require('cc.name_events').check(inst)
end

--- The instance's effective title: the persisted name, else a queued
--- (non-placeholder) rename. Nil when the session is unnamed.
---@param inst cc.Instance
---@return string?
function M._current_session_name(inst)
  if inst.session_name and inst.session_name ~= '' then return inst.session_name end
  if inst.pending_session_name and inst.pending_session_name ~= ''
      and not inst.transient_rename_active then
    return inst.pending_session_name
  end
  return nil
end

--- Send a rename through the live Claude process. The CLI's `rename_session`
--- writes the `custom-title` transcript record itself and pushes the title to
--- the claude.ai session when a Remote Control bridge is up, so the caller
--- must not also append the record. Returns false when no live process with
--- that capability exists (codex, exited process, test stubs), in which case
--- the caller persists the record directly.
---@param inst cc.Instance
---@param name string non-empty, already deduped title
---@return boolean sent
local function send_live_rename(inst, name)
  local provider = inst.provider
  if not provider or type(provider.rename_session) ~= 'function' then return false end
  local process = inst.process
  if not process or type(process.is_alive) ~= 'function' or not process:is_alive() then
    return false
  end
  return provider:rename_session(name) ~= nil
end

--- Collect session names from every live instance except `exclude`. Used by
--- the rename path to dedupe against in-memory titles that aren't yet on
--- disk (two queued sessions racing before either has a transcript).
---@param exclude cc.Instance?
---@return string[]
function M._live_taken_names(exclude)
  local out = {}
  for _, inst in pairs(instances) do
    if inst ~= exclude then
      if inst.session_name and inst.session_name ~= '' then
        table.insert(out, inst.session_name)
      end
      if inst.pending_session_name and inst.pending_session_name ~= ''
          and not inst.transient_rename_active then
        table.insert(out, inst.pending_session_name)
      end
    end
  end
  return out
end

--- Persist a user-chosen session title. With a live Claude process the
--- rename is sent as a `rename_session` control request: the CLI writes the
--- `custom-title` JSONL record (the same format the TUI uses) and, when
--- Remote Control is on, retitles the claude.ai session too. Without a live
--- process the record is appended directly; if the transcript does not exist
--- yet the name is stashed on the instance and flushed by
--- `_flush_pending_rename` once the JSONL appears on disk.
---
--- `opts.silent` suppresses user-facing notifications. `opts.transient` makes
--- the call display-only: the placeholder is shown in the statusline via
--- `pending_session_name`, but never persisted to disk and never flushed.
--- The auto-rename feature uses this combination to surface "naming…"
--- feedback while its subprocess runs.
---@param inst cc.Instance
---@param args string raw arguments after `/rename `
---@param opts { silent: boolean?, transient: boolean? }?
function M._handle_rename(inst, args, opts)
  opts = opts or {}
  local name = args:match('^%s*(.-)%s*$') or ''
  local history = require('cc.history')
  local session_id = inst.last_session_id
  if name == '' then
    local current = inst.session_name
    local pending = inst.pending_session_name
    if pending and pending ~= '' then
      vim.notify('cc.nvim /rename: pending title is "' .. pending .. '" (will persist when session begins) — usage: /rename <name>', vim.log.levels.INFO)
    elseif current and current ~= '' then
      vim.notify('cc.nvim /rename: current title is "' .. current .. '" — usage: /rename <name>', vim.log.levels.INFO)
    else
      vim.notify('cc.nvim /rename: usage: /rename <name>', vim.log.levels.INFO)
    end
    return
  end
  if opts.transient then
    -- Display-only placeholder: surface via pending_session_name so the
    -- statusline picks it up, but mark the instance so flush + auto-rename
    -- callback know this name must never be persisted. Skips dedupe because
    -- the placeholder string is configured per-user and is never written.
    inst.pending_session_name = name
    inst.transient_rename_active = true
    M._apply_session_buf_names(inst, name)
    require('cc.statusline').refresh(inst)
    return
  end
  -- Any prior transient placeholder is being replaced by a real rename.
  inst.transient_rename_active = nil

  -- Provider-native rename (codex: thread/name/set). The provider owns
  -- persistence; no local JSONL is written and no cwd-wide dedupe applies.
  if inst.provider and inst.provider.rename then
    local function apply_locally()
      inst.session_name = name
      inst.pending_session_name = nil
      M._apply_session_buf_names(inst, name)
      require('cc.statusline').refresh(inst)
    end
    local sent = inst.provider:rename(name, function(rok, rerr)
      if not rok and not opts.silent then
        vim.notify('cc.nvim /rename: ' .. tostring(rerr or 'rename failed'), vim.log.levels.ERROR)
      end
    end)
    if sent then
      apply_locally()
      if not opts.silent then
        vim.notify('cc.nvim: session renamed to "' .. name .. '"', vim.log.levels.INFO)
      end
    else
      -- Thread not started yet: queue and flush once the session begins.
      inst.pending_session_name = name
      M._apply_session_buf_names(inst, name)
      require('cc.statusline').refresh(inst)
      if not opts.silent then
        vim.notify('cc.nvim: rename queued — will persist when session begins', vim.log.levels.INFO)
      end
    end
    return
  end

  -- Resolve a unique title before persisting or naming the buffer. Without
  -- this, two sessions sharing a name collide both in the picker and in the
  -- `cc-<title>` buffer namespace (E95 from nvim_buf_set_name). Re-applying
  -- the current name skips the check: pre-init the session id is unknown,
  -- so the on-disk copy of our own title would otherwise read as taken.
  if name ~= inst.session_name then
    name = history.find_unique_session_name(name, nil, session_id, M._live_taken_names(inst))
  end
  if send_live_rename(inst, name) then
    inst.session_name = name
    inst.pending_session_name = nil
    M._apply_session_buf_names(inst, name)
    if not opts.silent then
      vim.notify('cc.nvim: session renamed to "' .. name .. '"', vim.log.levels.INFO)
    end
    require('cc.statusline').refresh(inst)
    return
  end
  local path = session_id and session_id ~= '' and history.session_path(session_id) or nil
  if not path then
    -- Pre-begin or transcript not yet flushed: stash the name and rename the
    -- buffer immediately for visual feedback. `_flush_pending_rename` will
    -- persist it on the next router event that proves the file exists.
    inst.pending_session_name = name
    M._apply_session_buf_names(inst, name)
    require('cc.statusline').refresh(inst)
    if not opts.silent then
      vim.notify('cc.nvim: rename queued — will persist when session begins', vim.log.levels.INFO)
    end
    return
  end
  local ok, err = history.append_custom_title(path, session_id, name)
  if not ok then
    vim.notify('cc.nvim /rename: failed to write title: ' .. tostring(err), vim.log.levels.ERROR)
    return
  end
  inst.session_name = name
  inst.pending_session_name = nil
  M._apply_session_buf_names(inst, name)
  if not opts.silent then
    vim.notify('cc.nvim: session renamed to "' .. name .. '"', vim.log.levels.INFO)
  end
  require('cc.statusline').refresh(inst)
end

--- Flush a pending pre-begin rename to disk if both the name and the
--- transcript file are now available. Silent on no-op; warns only on
--- write failure. Safe to call from any router event.
---
--- A transient placeholder (set by auto-rename to show "naming…" feedback)
--- is intentionally skipped — it lives in `pending_session_name` for the
--- statusline's benefit but must never be persisted.
---@param inst cc.Instance
function M._flush_pending_rename(inst)
  if inst and inst.transient_rename_active then return end
  local name = inst and inst.pending_session_name
  if not name or name == '' then return end
  -- Provider-native rename (codex): flush through thread/name/set.
  if inst.provider and inst.provider.rename then
    local sent = inst.provider:rename(name, function() end)
    if sent then
      inst.session_name = name
      inst.pending_session_name = nil
      M._apply_session_buf_names(inst, name)
      require('cc.statusline').refresh(inst)
    end
    return
  end
  local session_id = inst.last_session_id
  local history = require('cc.history')
  -- Re-dedupe at flush time: other sessions may have claimed the queued name
  -- between the original `/rename` and now.
  name = history.find_unique_session_name(name, nil, session_id, M._live_taken_names(inst))
  if send_live_rename(inst, name) then
    inst.session_name = name
    inst.pending_session_name = nil
    M._apply_session_buf_names(inst, name)
    require('cc.statusline').refresh(inst)
    return
  end
  if not session_id or session_id == '' then return end
  local path = history.session_path(session_id)
  if not path then return end
  local ok, err = history.append_custom_title(path, session_id, name)
  if not ok then
    vim.notify('cc.nvim /rename: failed to write queued title: ' .. tostring(err), vim.log.levels.ERROR)
    inst.pending_session_name = nil
    return
  end
  inst.session_name = name
  inst.pending_session_name = nil
  M._apply_session_buf_names(inst, name)
  require('cc.statusline').refresh(inst)
end

--- Public: rename the current session (same code path as `/rename <name>`).
--- Persists a `custom-title` JSONL record (via the CLI when a Claude process
--- is live, else directly) so the rename round-trips with the upstream TUI,
--- and retitles the claude.ai session when Remote Control is on. Passing an
--- empty/nil name reports the current title instead of erroring.
---@param name string?
function M.rename(name)
  local inst = get_current_instance()
  if not inst then
    vim.notify('cc.nvim: not open. Run :CcNew first.', vim.log.levels.WARN)
    return
  end
  M._handle_rename(inst, name or '')
end

--- Public: interrupt a turn without killing the CLI process. Routed through
--- the provider (claude: interrupt control_request; codex: turn/interrupt).
--- The "Interrupted" notice renders on acknowledgement. With `bufnr` (output
--- or prompt) the target instance is interrupted wherever it is; without it,
--- the instance owning the current buffer.
---@param bufnr integer?
---@return boolean ok
---@return string? err
function M.stop(bufnr)
  local inst
  if bufnr ~= nil then
    inst = type(bufnr) == 'number' and find_instance(bufnr) or nil
    if not inst then return false, 'no cc.nvim instance owns buffer ' .. tostring(bufnr) end
  else
    inst = get_current_instance()
    if not inst then return false, 'current buffer is not a cc.nvim buffer' end
  end
  if not inst.process or not inst.process:is_alive() then return false, 'agent process is not running' end
  if not inst.session or not inst.session.turn_active then return false, 'no turn active' end
  if inst.session.interrupt_pending then return false, 'interrupt already pending' end
  local sent
  if inst.provider then
    sent = inst.provider:interrupt()
  else
    sent = inst.process.send_control_interrupt and inst.process:send_control_interrupt()
  end
  if not sent then return false, 'interrupt could not be sent' end
  inst.session.interrupt_pending = true
  require('cc.statusline').refresh(inst)
  return true
end

--- Public: close a cc.nvim session (kill process, close windows, wipe
--- buffers). With `bufnr` (output or prompt) the target instance is closed
--- wherever it is; without it, the instance owning the current buffer.
---@param bufnr integer?
---@return boolean ok
---@return string? err
function M.close(bufnr)
  local inst
  if bufnr ~= nil then
    inst = type(bufnr) == 'number' and find_instance(bufnr) or nil
    if not inst then return false, 'no cc.nvim instance owns buffer ' .. tostring(bufnr) end
  else
    inst = get_current_instance()
    if not inst then return false, 'current buffer is not a cc.nvim buffer' end
  end
  close_instance(inst)
  return true
end

--- Public: toggle visibility (close if current buffer is cc, else open new).
function M.toggle()
  local inst = get_current_instance()
  if inst and inst.process and inst.process:is_alive() then
    close_instance(inst)
  else
    M.open()
  end
end

--- Public: toggle auto-sizing of the prompt window. Pass 'on' or 'off' to
--- set explicitly; nil toggles. Notifies the new state.
---@param state 'on'|'off'|nil
function M.prompt_autosize(state)
  local inst = get_current_instance()
  if not inst then
    vim.notify('cc.nvim: not in a cc buffer', vim.log.levels.WARN)
    return
  end
  local enabled = require('cc.autosize').toggle(inst, state)
  vim.notify('cc.nvim: prompt autosize ' .. (enabled and 'on' or 'off'), vim.log.levels.INFO)
end

--- Public: set fold level on the output buffer's window.
---@param level integer 0..4
function M.set_fold_level(level)
  local inst = get_current_instance()
  if inst and inst.output then
    inst.output:set_fold_level(level)
  end
end

--- Public: slash commands available in the current session (for completion).
---@return string[]?
function M.get_slash_commands()
  local inst = get_current_instance()
  if inst and inst.session then return inst.session.slash_commands end
  return nil
end

--- Public: user-invocable skills available in the current session.
---@return string[]?
function M.get_skills()
  local inst = get_current_instance()
  if inst and inst.session then return inst.session.skills end
  return nil
end

--- Answer a pending permission by control request ID. Allow is always once.
---@param request_id string|number
---@param behavior 'allow'|'deny'
---@param message string? denial message sent to the model
---@return boolean resolved false for an unknown/resolved ID or invalid behavior
function M.resolve_permission(request_id, behavior, message)
  for _, inst in pairs(instances) do
    local entry = inst.pending_permissions and inst.pending_permissions[request_id]
    if entry and entry.resolve then return entry.resolve(behavior, message) end
  end
  return false
end

--- Return provider-neutral, JSON-safe snapshots of every registered instance.
--- Internal provider/process/buffer objects are deliberately not exposed.
---@return table[]
function M.list_instances()
  local State = require('cc.instance_state')
  local Delegation = require('cc.delegation')
  local snapshots = {}
  for output_bufnr, inst in pairs(instances) do
    -- Sidebar renders and `agents` inventories land here: real activity, so
    -- it is where dead children are pruned (never on a timer).
    Delegation.reconcile(inst)
    local session = inst.session
    local provider = inst.provider and inst.provider.name or nil
    local prompt_bufnr = inst.prompt and inst.prompt.bufnr or nil
    if type(output_bufnr) == 'number' and type(prompt_bufnr) == 'number'
        and (provider == 'claude' or provider == 'codex' or provider == 'gemini') then
      local pending = {}
      for _, entry in pairs(inst.pending_permissions or {}) do
        if entry.resolve then
          pending[#pending + 1] = {
            request_id = entry.request_id, kind = entry.kind, tool_name = entry.tool_name,
            input = vim.deepcopy(entry.input), opened_at = entry.opened_at,
            deferred = entry.deferred == true, deferred_at = entry.deferred_at or vim.NIL,
          }
        end
      end
      table.sort(pending, function(a, b) return tostring(a.request_id) < tostring(b.request_id) end)
      local holds = {}
      for id, hold in pairs(session and session.peer_holds or {}) do
        holds[#holds + 1] = {
          messageUuid = id, from = hold.from, fromName = hold.from_name or vim.NIL,
          state = hold.state, cause = hold.cause or vim.NIL, outcome = hold.outcome or vim.NIL,
          at = hold.at,
        }
      end
      table.sort(holds, function(a, b) return a.at < b.at end)
      snapshots[#snapshots + 1] = {
        awaiting_permission = inst.awaiting_permission == true,
        pending_permissions = pending,
        outputBufnr = output_bufnr,
        promptBufnr = prompt_bufnr,
        sessionId = inst.last_session_id or (session and session.id) or vim.NIL,
        name = inst.session_name or inst.pending_session_name or vim.NIL,
        provider = provider,
        model = (session and session.model) or vim.NIL,
        -- The CLI's live mode, from init and status messages; nil until init.
        permissionMode = (session and session.permission_mode) or vim.NIL,
        peerHolds = holds,
        cwd = inst.cwd or '',
        pid = (inst.process and inst.process.pid) or vim.NIL,
        state = State.get(inst),
        -- Output not yet viewed, whatever the state. `state` reports `unread`
        -- only when nothing busier applies; a `delegating` parent can have a
        -- report waiting too, and a display may want to show that.
        unseen = require('cc.seen').has_unseen_output(inst),
        -- Set while a prompt that timed out unanswered keeps the agent waiting.
        blocked = inst.blocked and {
          kind = inst.blocked.kind, toolName = inst.blocked.tool_name,
          input = vim.deepcopy(inst.blocked.input), at = inst.blocked.at,
        } or vim.NIL,
        untrusted = inst.untrusted and { root = inst.untrusted.root, fix = inst.untrusted.fix } or vim.NIL,
        turnElapsedMs = State.turn_elapsed_ms(inst) or vim.NIL,
        backgroundTaskCount = (session and session.background_task_count
          and session:background_task_count()) or 0,
        lastModifiedAt = (session and session.last_modified_at) or vim.NIL,
        delegateCount = Delegation.busy_count(inst),
        children = Delegation.children(inst),
      }
    end
  end
  table.sort(snapshots, function(a, b) return a.outputBufnr < b.outputBufnr end)
  return snapshots
end

--- Mark the instance owning `bufnr` (output or prompt) unread until it is
--- next viewed.
---@param bufnr integer
---@return boolean marked false when bufnr is not a cc.nvim buffer
function M.mark_unread(bufnr)
  local inst = type(bufnr) == 'number' and find_instance(bufnr) or nil
  if not inst then return false end
  require('cc.seen').mark_unread(inst)
  return true
end

--- Jump the instance owning `bufnr` (output or prompt) to the first line of
--- its latest turn's last agent message, scrolled to the top of the window.
---@param bufnr integer
---@return boolean? jumped nil when bufnr is not a cc.nvim buffer, false when
---  no turn has an agent message yet
function M.jump_to_last_message(bufnr)
  local inst = type(bufnr) == 'number' and find_instance(bufnr) or nil
  if not inst or not inst.output then return nil end
  return inst.output:jump_to_last_message(inst)
end

--- Jump the instance owning `bufnr` (output or prompt) to the next turn's
--- last agent message below its output cursor.
---@param bufnr integer
---@return boolean? jumped nil when bufnr is not a cc.nvim buffer, false when
---  no later turn has an agent message
function M.jump_to_next_message(bufnr)
  local inst = type(bufnr) == 'number' and find_instance(bufnr) or nil
  if not inst or not inst.output then return nil end
  return inst.output:jump_to_adjacent_message(1, inst)
end

--- Jump the instance owning `bufnr` (output or prompt) to the previous
--- turn's last agent message above its output cursor.
---@param bufnr integer
---@return boolean? jumped nil when bufnr is not a cc.nvim buffer, false when
---  no earlier turn has an agent message
function M.jump_to_prev_message(bufnr)
  local inst = type(bufnr) == 'number' and find_instance(bufnr) or nil
  if not inst or not inst.output then return nil end
  return inst.output:jump_to_adjacent_message(-1, inst)
end

--- Focus an existing instance by its output buffer, restoring its companion
--- layout through the same BufWinEnter path used by normal buffer navigation.
---@param output_bufnr integer
---@return boolean
function M.focus_instance(output_bufnr)
  if type(output_bufnr) ~= 'number' or output_bufnr % 1 ~= 0 then return false end
  local inst = instances[output_bufnr]
  if not inst or not inst.output or inst.output.bufnr ~= output_bufnr
      or not vim.api.nvim_buf_is_valid(output_bufnr) then
    return false
  end

  -- Focusing the output window would hide an open permission float. Land on
  -- the float instead.
  if inst.permission_winid and vim.api.nvim_win_is_valid(inst.permission_winid) then
    vim.api.nvim_set_current_win(inst.permission_winid)
    return true
  end

  if inst.output_winid and vim.api.nvim_win_is_valid(inst.output_winid)
      and vim.api.nvim_win_get_buf(inst.output_winid) == output_bufnr then
    vim.api.nvim_set_current_win(inst.output_winid)
  else
    local visible_win = vim.fn.bufwinid(output_bufnr)
    if visible_win ~= -1 then
      vim.api.nvim_set_current_win(visible_win)
    else
      leave_fixed_window()
      vim.api.nvim_set_current_buf(output_bufnr)
    end
  end
  -- An explicit focus reopens a prompt waiting on the user, even one put
  -- off with q/<Esc>.
  require('cc.permission_prompt').show_pending(inst)
  return true
end

--- Get the current instance (for dev commands like :CcDumpNdjson).
---@return cc.Instance?
function M._get_instance()
  return get_current_instance()
end

--- First instance whose provider matches `name` and whose transport is
--- alive. Used by cc.models to reuse a live subprocess instead of
--- spawning a one-shot.
---@param name string 'claude' | 'codex'
---@return cc.Instance?
function M._find_live_instance(name)
  for _, inst in pairs(instances) do
    if inst.provider and inst.provider.name == name
        and inst.process and inst.process:is_alive() then
      return inst
    end
  end
  return nil
end

--- Test-only: clear the module-level instances registry. Allows a shared
--- test nvim to simulate fresh module state across cases.
function M._reset_instances()
  for k in pairs(instances) do instances[k] = nil end
  next_instance_id = 1
end

--- Test-only: register a fake instance keyed by `bufnr`. Lets specs drive
--- code paths that route through `get_current_instance()` without spawning
--- a real claude subprocess.
---@param bufnr integer
---@param inst table
function M._register_test_instance(bufnr, inst)
  instances[bufnr] = inst
  if inst.output and inst.output.bufnr and inst.prompt and inst.prompt.bufnr then
    pcall(function() require('cc.seen').attach(inst) end)
  end
end

return M
