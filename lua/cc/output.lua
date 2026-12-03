-- Output buffer: renders conversation state with foldable tree.
-- Fold level scheme (per-line, fed to foldexpr):
--   >1  User/Agent headers         (fold depth 1)
--    1  Turn content (agent text)
--   >2  Tool group header          (fold depth 2: the turn's tool calls)
--    2  Text, thinking and blanks inside the group
--   >3  Tool header                (fold depth 3 inside a group)
--    3  Tool input lines
--   >4  Tool result sub-header     (fold depth 4 inside a tool)
--    4  Tool result content
--
-- An agent turn with two or more tool calls gets one group. It runs from the
-- start of the turn through the end of the last call, taking in the text and
-- thinking between calls; only text after the last call (the summary) stays
-- at turn level. Text streamed after the latest call renders at turn level
-- until another call arrives and pulls it in. Empty "∴ Thinking..." lines
-- are dropped inside a group.
--
-- Every fold starts on its own visible header exactly one level below the
-- line above it, so one zo always opens one visible level. A turn with one
-- tool call therefore has it ungrouped one level shallower: header >2,
-- input 2, result >3/3. The second call in a turn creates the group after
-- the fact and moves everything down a level. A lone tool opens one
-- :CcFold level earlier than a grouped one; the group is just one more
-- branch in the tree.
--
-- User-facing :CcFold N maps to Vim foldlevel=N:
--   0 = turns collapsed (only User/Agent headers visible)
--   1 = turns open: tool groups and lone tools collapsed
--   2 = groups open with their tools collapsed; lone tools open, results collapsed (default)
--   3 = grouped tools open, results collapsed; lone tool results open
--   4 = everything visible

-- Carets (▸ folded, ▾ open) are inline virt_text extmarks at the start of
-- header lines, synced to Vim's fold state on CursorMoved.

local Advisor = require('cc.output.advisor')

local M = {}

local BUF_NAME_DEFAULT = 'cc-nvim-output'

-- Display-name overrides for tool headers. Keeps icon lookup and summary
-- logic keyed by the real tool name while presenting a friendlier label.
local TOOL_DISPLAY_NAMES = { Agent = 'Subagent', FileChange = 'Edit', advisor = 'Advisor' }
local function display_tool_name(name)
  return TOOL_DISPLAY_NAMES[name] or name or '?'
end

-- Fold depths of the tool tree. A grouped tool sits at depth 3 under its
-- group. A lone tool (the only call in its turn) sits at depth 2: every fold
-- must start on its own visible header, one level below its parent, so it
-- cannot skip the missing group level. Subagent Activity sections sit one
-- level below their parent Agent tool, and the subagent's own tools one
-- below that.
local TOOL_GROUP_DEPTH = 2
local TOOL_DEPTH = 3
local LONE_TOOL_DEPTH = 2
M.TOOL_GROUP_DEPTH = TOOL_GROUP_DEPTH
M.TOOL_DEPTH = TOOL_DEPTH

-- Header indent of a top-level tool: the turn-text indent outside a group,
-- two more inside one. Carets sit at a header's indent (see refresh_carets),
-- so indent and fold depth vary independently.
local TOOL_INDENT = 2
local GROUP_INDENT = 2
local NS_GROUP_INDENT = vim.api.nvim_create_namespace('cc.group_indent')
local LAST_MESSAGE_NS = vim.api.nvim_create_namespace('cc.last_message')
M.NS_GROUP_INDENT = NS_GROUP_INDENT
-- Diff highlights on Edit/MultiEdit/Write/FileChange input bodies.
local NS_DIFF = vim.api.nvim_create_namespace('cc.diff')

--- Normalize a foldexpr value (">3", 3) to its depth.
---@param fl string|integer|nil
---@return integer
local function fold_depth(fl)
  if type(fl) == 'number' then return fl end
  if type(fl) == 'string' then return tonumber(fl:match('%d+')) or 0 end
  return 0
end

--- Header line text for a tool group of `count` calls.
---@param count integer
---@return string
local function tool_group_header(count)
  local fmt = require('cc.config').options.tool_group_format
  local label
  if type(fmt) == 'function' then
    local ok, ret = pcall(fmt, count)
    if ok and type(ret) == 'string' then label = ret end
  end
  -- The default label lives here only, so rewording it is a one-line change.
  label = label or string.format('Work: %d tool call%s', count, count == 1 and '' or 's')
  return string.rep(' ', TOOL_INDENT) .. require('cc.icons').for_tool('ToolGroup') .. ' ' .. label
end

-- Per-buffer fold tracking (keyed by bufnr)
---@class cc.OutputBufState
---@field fold_levels table<integer, string|integer>  line number -> foldexpr value
---@field fold_headers table<integer, boolean>         line numbers that get a caret
---@field extmark_ids table<integer, integer>         line -> extmark id (1-indexed line)
---@field tool_blocks table<string, cc.OutputToolBlock> tool_use_id -> render metadata
---@field subagents table<string, cc.OutputSubagent> parent Agent tool_use_id -> Activity section
---@field tool_groups cc.OutputToolGroup[] every tool group header rendered, in buffer order
---@field empty_thinking table<integer, boolean> lines holding a "∴ Thinking..." with no text
---@field pending_subagent table<string, table[]>? subagent messages queued until the parent input renders
M._buf_state = {}

--- The tool calls of one agent turn with two or more of them, folded under
--- a header that counts them. The group runs from the start of the turn to
--- the end of its last call; only text after that call stays at turn level.
--- Subagent tool calls nest inside their Agent tool instead.
---@class cc.OutputToolGroup
---@field header_lnum integer 1-indexed line of the group header
---@field count integer tool calls in the group so far
---@field tool_ids string[] the turn's top-level tool_use ids, in order

--- Per agent turn tool bookkeeping. A turn ends at a user turn, notice or
--- result line; the next Agent: header starts a new one.
---@class cc.OutputTurn
---@field tool_ids string[] top-level tool_use ids rendered in this turn
---@field group cc.OutputToolGroup? set once the turn has a second tool call
---@field trail_start integer? first turn-level line after the latest call

--- Per-subagent "Activity:" section nested inside the parent Agent tool block.
--- Holds the subagent's own tool calls, results, text and thinking at fold
--- depth 4+. The section is created lazily with its first item so it never
--- exists as an empty single-line fold.
---@class cc.OutputSubagent
---@field parent_id string tool_use_id of the parent Agent call
---@field header_lnum integer 1-indexed line of the "Activity:" header
---@field end_lnum integer last line of the section; the next item inserts after it
---@field tool_count integer nested tool calls rendered so far
---@field last { kind: 'tool'|'text'|'thinking', tool_use_id: string?, text: string? }? most recent item, shown in the folded header

---@class cc.OutputToolBlock
---@field bufnr integer
---@field tool_use_id string id of the tool_use this block tracks
---@field tool_name string? tool name (e.g. "Bash", "Agent") — set at content_block_start
---@field input table? finalized tool_use input — set at content_block_stop
---@field header_lnum integer 1-indexed line number of the tool header (e.g. "  ▤ Read: /path")
---@field result_header_lnum integer? line where "▾ Output:" was inserted
---@field input_rendered boolean
---@field input_end_lnum integer? last line of rendered tool input; insertion point for tool_result
---@field depth integer? fold depth of the header line: 3 for top-level tools, 5 for tools nested inside a subagent Activity section (default 3)
---@field indent integer? header indent in columns: 2 for an ungrouped top-level tool, 4 grouped, parent + 4 when nested (default 2)
---@field running boolean? true while the tool's elapsed timer is ticking
---@field parent_id string? parent Agent tool_use_id when this tool ran inside a subagent
---@field advisor_resolved boolean? an advisor call whose result has rendered

---@class cc.Output
---@field bufnr integer
---@field winid integer?
---@field session cc.Session
---@field streaming_block_type string?
---@field streaming_tool_id string? currently-streaming tool_use id
---@field turn cc.OutputTurn? tool bookkeeping for the current agent turn
---@field _pending_delta_chunks string[]
---@field _pending_delta_kind string?
---@field _delta_timer userdata?
---@field _stream_revision integer
---@field _markdown_revision integer
---@field _last_markdown_update_ns number?
---@field _message_candidate integer? first line of the live turn's text after its last tool call
---@field _last_message integer? extmark on the first line of the latest finished turn's last agent message
local Output = {}
Output.__index = Output

---@param session cc.Session
---@param buf_name string? override buffer name (for multiple instances)
function M.new(session, buf_name)
  return setmetatable({
    bufnr = -1,
    winid = nil,
    session = session,
    buf_name = buf_name or BUF_NAME_DEFAULT,
    streaming_block_type = nil,
    streaming_tool_id = nil,
    streaming_prose_start_lnum = nil, ---@type integer? first line of the in-flight text/thinking block
    last_turn_role = nil, ---@type 'user'|'agent'|nil tracks consecutive turns
    agent_header_lnum = nil, ---@type integer? header line of current agent fold
    agent_end_lnum = nil, ---@type integer? last line of the most recent agent turn (anchor for the result/cost line)
    turn = nil,
    _pending_delta_chunks = {},
    _pending_delta_kind = nil,
    _delta_timer = nil,
    _stream_revision = 0,
    _markdown_revision = 0,
    _last_markdown_update_ns = nil,
  }, Output)
end

---@return integer
function Output:ensure_buffer()
  if self.bufnr > 0 and vim.api.nvim_buf_is_valid(self.bufnr) then
    return self.bufnr
  end
  self.bufnr = vim.api.nvim_create_buf(true, true)
  vim.api.nvim_buf_set_name(self.bufnr, self.buf_name)
  vim.bo[self.bufnr].buftype = 'nofile'
  vim.bo[self.bufnr].bufhidden = 'hide'
  vim.bo[self.bufnr].buflisted = true
  vim.bo[self.bufnr].swapfile = false
  vim.bo[self.bufnr].filetype = 'cc-output'
  vim.bo[self.bufnr].modifiable = false

  M._buf_state[self.bufnr] = {
    fold_levels = {},
    fold_headers = {},
    extmark_ids = {},
    tool_blocks = {},
    subagents = {},
    tool_groups = {},
    empty_thinking = {},
  }

  self:_setup_window_opts_for_buffer()
  self:_setup_autocmds()
  require('cc.highlight').apply_buffer_syntax(self.bufnr)
  return self.bufnr
end

--- Options cc overrides on the output window. Saved on entry, restored on
--- BufWinLeave so they don't leak to buffers that later occupy the window.
local OUTPUT_WIN_OPTS = {
  'foldmethod', 'foldexpr', 'foldenable', 'foldtext', 'foldlevel',
  'fillchars', 'winhighlight', 'number', 'relativenumber', 'signcolumn', 'wrap',
  'cursorline', 'cursorlineopt',
}

--- Install cc's fold engine once for a window showing this output. Keeping
--- this separate from WinEnter lets inactive/reused windows initialize before
--- history replay, while the guard preserves later user fold manipulation.
---@param winid integer
function Output:_ensure_fold_opts(winid)
  if not vim.api.nvim_win_is_valid(winid)
      or vim.api.nvim_win_get_buf(winid) ~= self.bufnr
      or vim.w[winid].cc_output_fold_initialized then
    return
  end
  local config = require('cc.config').options
  local ok_cc, cc = pcall(require, 'cc')
  local inst = ok_cc and cc and cc.find_instance and cc.find_instance(self.bufnr) or nil
  local winopts = require('cc.winopts')
  if inst and inst.user_winopts then
    winopts.save_table(winid, 'output', OUTPUT_WIN_OPTS, inst.user_winopts)
  else
    winopts.save(winid, 'output', OUTPUT_WIN_OPTS)
  end
  vim.wo[winid].foldmethod = 'expr'
  vim.wo[winid].foldexpr = "v:lua.require'cc.output'.foldexpr(v:lnum)"
  vim.wo[winid].foldenable = true
  vim.wo[winid].foldtext = "v:lua.require'cc.output'.foldtext()"
  vim.wo[winid].foldlevel = (inst and inst.user_fold_level) or config.default_fold_level
  vim.w[winid].cc_output_fold_initialized = true
end

--- Configure fold options and caret refresh on windows showing this buffer.
function Output:_setup_window_opts_for_buffer()
  local bufnr = self.bufnr
  local config = require('cc.config').options
  local winopts = require('cc.winopts')
  local group = vim.api.nvim_create_augroup('cc.output.win.' .. bufnr, { clear = true })
  vim.api.nvim_create_autocmd({ 'BufWinEnter', 'WinEnter' }, {
    group = group,
    buffer = bufnr,
    callback = function()
      local winid = vim.api.nvim_get_current_win()
      if vim.api.nvim_win_get_buf(winid) ~= bufnr then
        return
      end
      -- Skip transient appearances: during create_instance's `:split`,
      -- the new (output-bound) window briefly is current before
      -- set_current_buf(output) re-targets the actual output winid. Saving
      -- the wrong window's baseline would later cause BufWinLeave to
      -- restore cc-overridden values onto a non-output window.
      local ok_cc, cc = pcall(require, 'cc')
      local user_opts
      if ok_cc and cc and cc.find_instance then
        local inst = cc.find_instance(bufnr)
        if inst and inst.output_winid and inst.output_winid ~= winid then
          return
        end
        user_opts = inst and inst.user_winopts or nil
      end
      -- Source the restore baseline from inst.user_winopts (captured in
      -- create_instance before any cc autocmd fired). The output window
      -- is created via `:split` from the prompt window, so its inherited
      -- window-local values already reflect cc-prompt's overrides; and
      -- for "g+l" options like 'number', vim.go is corrupted by those
      -- overrides too. inst.user_winopts is the only reliable source of
      -- the user's pre-cc state.
      if user_opts then
        winopts.save_table(winid, 'output', OUTPUT_WIN_OPTS, user_opts)
      else
        winopts.save(winid, 'output', OUTPUT_WIN_OPTS)
      end
      -- Stash this winid where BufWinLeave can read it back. Inside
      -- BufWinLeave, nvim_get_current_win() may point at the destination
      -- window (mirrors the prompt-side bug fixed via cc_prompt_winid).
      vim.b[bufnr].cc_output_winid = winid
      -- Fold options and foldlevel are user-adjustable. Initialize them only
      -- when the buffer is first installed in this window; merely focusing the
      -- output must not recompute folds, re-enable folding after `zi`, or undo
      -- any explicit open/close choices.
      self:_ensure_fold_opts(winid)
      local sl_cfg = config.statusline or {}
      vim.wo[winid].fillchars = sl_cfg.enabled and 'fold: ,stl:─,stlnc:─' or 'fold: '
      -- Scope fold styling to the output window via winhighlight so the
      -- user's colorscheme Folded group is untouched elsewhere. Statusline
      -- mappings (StatusLine/StatusLineNC) are composed here too — this is
      -- the single owner of winhighlight for output windows.
      local wh = { 'Folded:CcFolded' }
      if sl_cfg.enabled then
        table.insert(wh, 'StatusLine:CcStl')
        table.insert(wh, 'StatusLineNC:CcStl')
      end
      vim.wo[winid].winhighlight = table.concat(wh, ',')
      vim.wo[winid].number = config.line_numbers and config.line_numbers.output or false
      vim.wo[winid].relativenumber = false
      vim.wo[winid].signcolumn = 'no'
      vim.wo[winid].wrap = config.wrap == nil or config.wrap.output ~= false
      -- The cursor follows the streaming line, and each paragraph is one
      -- wrapped buffer line, so a global 'cursorline' paints the whole
      -- paragraph and then jumps when the next one starts. When enabled,
      -- highlight only the cursor's screen row.
      local cursorline = config.cursorline ~= nil and config.cursorline.output == true
      vim.wo[winid].cursorline = cursorline
      if cursorline then vim.wo[winid].cursorlineopt = 'number,screenline' end
      -- If the cursor is at the last line, re-anchor the view so topline
      -- is computed correctly now that the window is focused and folds
      -- are about to be evaluated. Without this, pre-render done from an
      -- unfocused window (e.g. :CcResume) can leave the last line at the
      -- top of the viewport after the user focuses the window. Run
      -- synchronously so the fix lands before the first redraw and the
      -- user does not see a flicker of the wrong state.
      local cursor_row = vim.api.nvim_win_get_cursor(winid)[1]
      local line_count = vim.api.nvim_buf_line_count(bufnr)
      if cursor_row >= line_count then
        pcall(vim.cmd, 'normal! Gzb')
      end
      vim.schedule(function()
        M.refresh_carets(bufnr)
      end)
      -- Re-attach statusline so it survives window recreation (split/close
      -- cycles, tab switches, resume flow).
      local ok, cc = pcall(require, 'cc')
      if ok and cc and cc.find_instance then
        local inst = cc.find_instance(bufnr)
        if inst then
          require('cc.statusline').attach(inst, winid)
        end
      end
    end,
  })
  -- BufWinLeave fires when the cc buffer is replaced in a window (e.g. gf,
  -- :edit). Restore the window's prior options so the incoming buffer
  -- doesn't inherit cc's overrides. Does NOT fire on mere focus changes
  -- between windows, so cc windows keep their overrides while idle.
  vim.api.nvim_create_autocmd('BufWinLeave', {
    group = group,
    buffer = bufnr,
    callback = function()
      local saved_winid = vim.b[bufnr].cc_output_winid
      vim.b[bufnr].cc_output_winid = nil
      if saved_winid and vim.api.nvim_win_is_valid(saved_winid) then
        -- Capture the user's current foldlevel before winopts.restore swaps
        -- in the pre-cc baseline, so a later BufWinEnter can re-seed with it.
        local ok_cc, cc = pcall(require, 'cc')
        if ok_cc and cc and cc.find_instance then
          local inst = cc.find_instance(bufnr)
          if inst then
            inst.user_fold_level = vim.wo[saved_winid].foldlevel
          end
        end
        require('cc.statusline').detach(saved_winid)
        winopts.restore(saved_winid, 'output', OUTPUT_WIN_OPTS)
        vim.w[saved_winid].cc_output_fold_initialized = nil
      end
    end,
  })
end

--- Listen for events that may change fold state.
function Output:_setup_autocmds()
  local bufnr = self.bufnr
  local group = vim.api.nvim_create_augroup('cc.output.buf.' .. bufnr, { clear = true })
  vim.api.nvim_create_autocmd({ 'CursorMoved', 'CursorMovedI', 'WinScrolled' }, {
    group = group,
    buffer = bufnr,
    callback = function()
      M.refresh_carets(bufnr)
    end,
  })
  vim.api.nvim_create_autocmd('BufWipeout', {
    group = group,
    buffer = bufnr,
    once = true,
    callback = function()
      self:_cancel_delta_timer()
      self._pending_delta_chunks = {}
      self._pending_delta_kind = nil
    end,
  })
end

do
  local ft = require('cc.output.foldtext')
  M.foldexpr = ft.foldexpr
  M.foldtext = ft.foldtext
  M.default_foldtext = ft.default_foldtext
  M.refresh_carets = ft.refresh_carets
  M.refresh_caret = ft.refresh_caret
  M.schedule_refresh_carets = ft.schedule_refresh_carets
end

--- Set the window displaying this output buffer (used to auto-scroll).
function Output:set_window(winid)
  self.winid = winid
  self:_ensure_fold_opts(winid)
end

--- Rename the output buffer (e.g. to reflect a session title). No-op on empty
--- input or if the buffer isn't yet created. Wrapped in pcall so a name
--- collision (E95) doesn't abort the caller.
---@param name string
function Output:set_buf_name(name)
  if not name or name == '' then return end
  self.buf_name = name
  if self.bufnr > 0 and vim.api.nvim_buf_is_valid(self.bufnr) then
    pcall(vim.api.nvim_buf_set_name, self.bufnr, name)
  end
end

--- Append lines to end of buffer. fold_levels is a same-length array of
--- fold expression values for each appended line; nil means inherit from
--- previous line (or 0 if none).
---@param lines string[]
---@param fold_levels (string|integer)[]? optional, one per line
---@param is_header boolean? whether the FIRST line is a fold header (gets caret)
---@return integer first_line_num 1-indexed line of the first new line
function Output:_append(lines, fold_levels, is_header)
  local was_following = self:_is_following_tail()
  local bufnr = self:ensure_buffer()
  local state = M._buf_state[bufnr]
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local replace_empty = line_count == 1
    and vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1] == ''

  -- Collapse consecutive blank lines: if buffer already ends with a blank
  -- line, strip leading blanks from the input so we never get double gaps.
  if not replace_empty and not is_header and #lines > 0 then
    local last_buf_line = vim.api.nvim_buf_get_lines(bufnr, line_count - 1, line_count, false)[1] or ''
    if vim.trim(last_buf_line) == '' then
      while #lines > 0 and lines[1] == '' do
        -- Preserve separator intent across the collapse. If the dropped
        -- blank wanted a lower fold level than the existing trailing
        -- blank (e.g. a turn-boundary separator at level 0 meeting a
        -- level-1 trailing blank from the prior fold's content), demote
        -- the existing blank so it survives when its enclosing fold
        -- collapses.
        local dropped_fl = fold_levels and fold_levels[1]
        if dropped_fl ~= nil then
          local function to_num(v)
            if type(v) == 'number' then return v end
            if type(v) == 'string' then return tonumber(v:match('[>%<]?(%d+)')) or 0 end
            return 0
          end
          if to_num(dropped_fl) < to_num(state.fold_levels[line_count]) then
            state.fold_levels[line_count] = dropped_fl
          end
        end
        table.remove(lines, 1)
        if fold_levels and #fold_levels > 0 then
          table.remove(fold_levels, 1)
        end
      end
    end
  end

  if #lines == 0 then
    return line_count
  end

  local first_lnum = replace_empty and 1 or (line_count + 1)

  -- Record fold levels BEFORE inserting lines. Vim evaluates foldexpr
  -- synchronously during nvim_buf_set_lines; if state.fold_levels isn't
  -- populated yet, foldexpr returns 0 and the cached result sticks, leaving
  -- nested content (tool results, etc.) unfolded at default_fold_level.
  for i, _ in ipairs(lines) do
    local lnum = first_lnum + i - 1
    local fl = fold_levels and fold_levels[i]
    if fl ~= nil then
      state.fold_levels[lnum] = fl
    else
      state.fold_levels[lnum] = state.fold_levels[lnum - 1] or 0
    end
  end
  if is_header then
    state.fold_headers[first_lnum] = true
  end

  vim.bo[bufnr].modifiable = true
  if replace_empty then
    -- Splash extmark uses virt_lines_above on the empty buffer's first line;
    -- if it survives into streaming, the virtual rows above line 1 confuse
    -- Gzb's bottom-anchor calc and topline drifts to the cursor line.
    require('cc.splash').clear(bufnr)
    vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, lines)
  else
    vim.api.nvim_buf_set_lines(bufnr, line_count, line_count, false, lines)
  end
  vim.bo[bufnr].modifiable = false

  -- Track new fold headers so we can close deep ones later. With
  -- foldmethod=expr, once the user has manually opened any fold (zo), Vim
  -- leaves subsequently-created folds in the open state even when foldlevel
  -- says they should be closed. We can't close them immediately — a fresh
  -- ">N" header on the last buffer line is a single-line fold that zc
  -- skips over and closes the enclosing parent instead — so defer the
  -- close until subsequent appends have given the fold real content.
  for i = 1, #lines do
    local lnum = first_lnum + i - 1
    local fl = state.fold_levels[lnum]
    if type(fl) == 'string' then
      local depth = tonumber(fl:match('[>%<]?(%d+)'))
      if depth and depth > 0 then
        state.pending_fold_closes = state.pending_fold_closes or {}
        table.insert(state.pending_fold_closes, { lnum = lnum, depth = depth })
      end
    end
  end

  -- Close any folds that have just become closeable (a header followed by
  -- ≥1 content line) BEFORE the next redraw, so the user never sees a
  -- briefly-expanded tool-result block flash open and then collapse.
  -- Then anchor — fold close shrinks visible content above, so the
  -- previously-anchored view is no longer at the bottom.
  M._flush_pending_fold_closes(bufnr)
  if was_following then
    self:_follow_tail()
  end
  M.schedule_refresh_carets(bufnr)
  return first_lnum
end

--- Move every tracked line reference at or below `from` by `delta` lines:
--- per-line state tables, tool blocks, groups, subagent sections, pending
--- fold closes and the turn anchors. Callers insert or delete the buffer
--- lines themselves; _insert_lines and _delete_line are the two users.
---@param from integer 1-indexed first line that moves
---@param delta integer
function Output:_shift_line_refs(from, delta)
  local state = M._buf_state[self.bufnr]
  local function shift_int_keyed(tbl)
    local shifted = {}
    for lnum, v in pairs(tbl) do
      if type(lnum) == 'number' and lnum >= from then
        shifted[lnum + delta] = v
      else
        shifted[lnum] = v
      end
    end
    return shifted
  end
  state.fold_levels = shift_int_keyed(state.fold_levels)
  state.fold_headers = shift_int_keyed(state.fold_headers)
  state.extmark_ids = shift_int_keyed(state.extmark_ids)
  state.empty_thinking = shift_int_keyed(state.empty_thinking or {})

  local function moved(lnum)
    if lnum and lnum >= from then return lnum + delta end
    return lnum
  end
  for _, meta in pairs(state.tool_blocks) do
    meta.header_lnum = moved(meta.header_lnum)
    meta.result_header_lnum = moved(meta.result_header_lnum)
    meta.input_end_lnum = moved(meta.input_end_lnum)
  end
  for _, h in ipairs(state.pending_fold_closes or {}) do
    h.lnum = moved(h.lnum)
  end
  for _, group in ipairs(state.tool_groups or {}) do
    group.header_lnum = moved(group.header_lnum)
  end
  for _, sub in pairs(state.subagents or {}) do
    sub.header_lnum = moved(sub.header_lnum)
    sub.end_lnum = moved(sub.end_lnum)
  end
  self.agent_header_lnum = moved(self.agent_header_lnum)
  self.agent_end_lnum = moved(self.agent_end_lnum)
  self.streaming_prose_start_lnum = moved(self.streaming_prose_start_lnum)
  if self.turn then
    self.turn.trail_start = moved(self.turn.trail_start)
  end
  self._message_candidate = moved(self._message_candidate)
end

--- Delete one plain (non-header) line and shift the line state below it.
--- Deleting, unlike rewriting, adjusts marks and folds correctly.
---@param lnum integer 1-indexed
function Output:_delete_line(lnum)
  local bufnr = self.bufnr
  local state = M._buf_state[bufnr]
  state.fold_levels[lnum] = nil
  state.fold_headers[lnum] = nil
  state.empty_thinking[lnum] = nil
  local caret = state.extmark_ids[lnum]
  if caret then
    pcall(vim.api.nvim_buf_del_extmark, bufnr, vim.api.nvim_create_namespace('cc.carets'), caret)
    state.extmark_ids[lnum] = nil
  end
  if state.pending_fold_closes then
    state.pending_fold_closes = vim.tbl_filter(function(h) return h.lnum ~= lnum end,
      state.pending_fold_closes)
  end
  if self.agent_end_lnum == lnum then self.agent_end_lnum = lnum - 1 end
  if self.turn and self.turn.trail_start == lnum then
    -- The next line (if any) takes its place once the refs shift up.
    if lnum >= vim.api.nvim_buf_line_count(bufnr) then self.turn.trail_start = nil end
  end
  -- A markdown region ending on the deleted tail row would otherwise pin
  -- its end to EOF and grow with every later append.
  require('cc.md_highlight').before_delete_row(bufnr, lnum - 1)
  vim.bo[bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(bufnr, lnum - 1, lnum, false, {})
  vim.bo[bufnr].modifiable = false
  self:_shift_line_refs(lnum + 1, -1)
end

--- Insert lines into the middle of the buffer at start_lnum (1-indexed),
--- shifting all tracked line-number state (fold_levels, fold_headers,
--- extmark_ids, tool_blocks line refs, agent_header_lnum) down by #lines.
--- Used when a tool_result arrives while a later tool is still streaming:
--- the Output: block must land after the owning tool's input, not at the
--- end of the buffer where later tool headers already live.
---@param start_lnum integer 1-indexed; new lines insert BEFORE this line
---@param lines string[]
---@param fold_levels (string|integer)[]?
---@param is_header boolean? whether the FIRST inserted line registers a caret
function Output:_insert_lines(start_lnum, lines, fold_levels, is_header)
  local bufnr = self:ensure_buffer()
  local state = M._buf_state[bufnr]
  local n = #lines
  if n == 0 then return end

  local line_count = vim.api.nvim_buf_line_count(bufnr)
  if start_lnum > line_count then
    -- Insertion point is past end; just append instead of shifting.
    self:_append(lines, fold_levels, is_header)
    return
  end

  local was_following = self:_is_following_tail()
  self:_shift_line_refs(start_lnum, n)

  for i = 1, n do
    local lnum = start_lnum + i - 1
    local fl = fold_levels and fold_levels[i]
    if fl ~= nil then
      state.fold_levels[lnum] = fl
    else
      state.fold_levels[lnum] = state.fold_levels[lnum - 1] or 0
    end
  end
  if is_header then
    state.fold_headers[start_lnum] = true
  end

  vim.bo[bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(bufnr, start_lnum - 1, start_lnum - 1, false, lines)
  vim.bo[bufnr].modifiable = false

  for i = 1, n do
    local lnum = start_lnum + i - 1
    local fl = state.fold_levels[lnum]
    if type(fl) == 'string' then
      local depth = tonumber(fl:match('[>%<]?(%d+)'))
      if depth and depth > 0 then
        state.pending_fold_closes = state.pending_fold_closes or {}
        table.insert(state.pending_fold_closes, { lnum = lnum, depth = depth })
      end
    end
  end

  M._flush_pending_fold_closes(bufnr)
  if was_following then
    self:_follow_tail()
  end
  M.schedule_refresh_carets(bufnr)
end

--- Close any deferred new fold headers whose depth exceeds foldlevel in
--- each window showing this buffer. Only closes when the fold has grown
--- past a single line (so zc targets it, not its parent) or when the
--- header is known to be complete. Preserves the user's manually-opened
--- folds (they pre-date this call and aren't in the pending list).
---@param bufnr integer
function M._flush_pending_fold_closes(bufnr)
  local state = M._buf_state[bufnr]
  if not state or not state.pending_fold_closes then return end
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local remaining = {}
  local ready = {}
  for _, h in ipairs(state.pending_fold_closes) do
    -- A following line must belong to this fold. During interleaved
    -- subagent updates a header can sit immediately before another tool
    -- or section; zc on that single-line fold closes its parent instead.
    local next_fl = state.fold_levels[h.lnum + 1]
    local next_depth = type(next_fl) == 'number' and next_fl
      or tonumber(tostring(next_fl):match('[><]?(%d+)')) or 0
    local starts_sibling = type(next_fl) == 'string'
      and next_fl:sub(1, 1) == '>' and next_depth == h.depth
    if h.lnum < line_count and next_depth >= h.depth and not starts_sibling then
      table.insert(ready, h)
    else
      table.insert(remaining, h)
    end
  end
  state.pending_fold_closes = remaining
  if #ready == 0 then return end
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(w) == bufnr then
      local wfl = vim.wo[w].foldlevel
      vim.api.nvim_win_call(w, function()
        -- Save and restore the view only when some fold actually needs zc.
        local todo = {}
        for _, h in ipairs(ready) do
          if h.depth > wfl and vim.fn.foldclosed(h.lnum) == -1 then
            todo[#todo + 1] = h
          end
        end
        if #todo == 0 then return end
        local view = vim.fn.winsaveview()
        for _, h in ipairs(todo) do
          -- An earlier zc may have closed a fold around this one.
          if vim.fn.foldclosed(h.lnum) == -1 then
            vim.api.nvim_win_set_cursor(w, { h.lnum, 0 })
            pcall(vim.cmd, 'silent! normal! zc')
          end
        end
        vim.fn.winrestview(view)
      end)
    end
  end
end

--- Append text to the last line. New lines spawned by embedded \n inherit
--- fold level from the current last line.
---@param text string
---@param opts? { anchor_tail: boolean }
function Output:_append_to_last_line(text, opts)
  opts = opts or {}
  local anchor_tail = opts.anchor_tail ~= false
  local was_following = anchor_tail and self:_is_following_tail()
  local bufnr = self:ensure_buffer()
  local state = M._buf_state[bufnr]
  vim.bo[bufnr].modifiable = true
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local last_row = line_count - 1
  local last_line = vim.api.nvim_buf_get_lines(bufnr, last_row, last_row + 1, false)[1] or ''

  -- Insert at the end of the line rather than replacing it. Replacing the
  -- whole line collapsed the streaming markdown region that ends on it
  -- (Tree-sitter clamps a range end inside a replaced span to its start),
  -- so earlier inline styling on the line blinked off until the next
  -- markdown update. An insert at the range end extends it instead.
  local col = #last_line
  local chunks = vim.split(text, '\n', { plain = true })
  if #chunks == 1 then
    vim.api.nvim_buf_set_text(bufnr, last_row, col, last_row, col, { chunks[1] })
  else
    local indent = '  '
    local new_lines = { chunks[1] }
    for i = 2, #chunks do
      table.insert(new_lines, indent .. chunks[i])
    end
    -- Record fold levels before the edit so foldexpr sees them.
    local inherit = state.fold_levels[last_row + 1] or 0
    for i = 2, #chunks do
      state.fold_levels[last_row + i] = inherit
    end
    vim.api.nvim_buf_set_text(bufnr, last_row, col, last_row, col, new_lines)
  end
  vim.bo[bufnr].modifiable = false
  if anchor_tail and was_following then
    self:_follow_tail()
  end
end

--- Replace the text of one existing line in place.
---
--- This must not go through nvim_buf_set_lines or nvim_buf_set_text. Both
--- adjust marks for the replaced range as if the line had been deleted and
--- re-inserted (mark_adjust with MAXLNUM), and foldMarkAdjust then shortens
--- every fold that starts at that line by one. The incremental fold update
--- that follows only re-evaluates the changed line and the one above it, so
--- the line dropped from the fold's end is never re-added. Tool headers are
--- fold headers rewritten every second by the elapsed timer, so their fold
--- lost one line per tick until content spilled out below the closed fold and
--- the view jumped. setbufline() uses ml_replace() with no mark adjustment and
--- leaves the fold tree intact. Replacing the *last* line of a fold (as
--- _append_to_last_line does) is harmless: the update range covers the fold
--- end and re-extends it in the same call.
---@param lnum integer 1-indexed
---@param text string
function Output:_set_line(lnum, text)
  local bufnr = self.bufnr
  vim.bo[bufnr].modifiable = true
  vim.fn.setbufline(bufnr, lnum, text)
  vim.bo[bufnr].modifiable = false
end

--- Return the screen-row height of the output buffer's last line. Unlike a
--- display-width estimate, nvim_win_text_height accounts for real window
--- width, wrapping options, folds, and decorations.
---@return integer?
function Output:_tail_text_height()
  if not self.winid or not vim.api.nvim_win_is_valid(self.winid) then return nil end
  if vim.api.nvim_win_get_buf(self.winid) ~= self.bufnr then return nil end
  local row = vim.api.nvim_buf_line_count(self.bufnr) - 1
  local ok, height = pcall(vim.api.nvim_win_text_height, self.winid, {
    start_row = row,
    end_row = row,
  })
  if not ok or type(height) ~= 'table' then return nil end
  return height.all
end

function Output:_cancel_delta_timer()
  local timer = self._delta_timer
  self._delta_timer = nil
  if not timer then return end
  pcall(function() timer:stop() end)
  pcall(function()
    if not timer:is_closing() then timer:close() end
  end)
end

function Output:_schedule_delta_flush()
  if self._delta_timer then return end
  local cfg = require('cc.config').options.streaming
  local interval = cfg and cfg.render_interval_ms or 33
  local timer
  timer = vim.defer_fn(function()
    if self._delta_timer ~= timer then return end
    self._delta_timer = nil
    self:flush_pending_delta()
  end, interval)
  self._delta_timer = timer
end

--- Update the live Markdown region no faster than streaming.markdown_hz.
--- A negative rate suppresses live updates; force=true always catches the
--- parser up at the content-block boundary.
---@param force boolean?
function Output:_maybe_update_streaming_markdown(force)
  if not self.streaming_prose_start_lnum then return end
  if self._markdown_revision == self._stream_revision then return end

  local cfg = require('cc.config').options.streaming
  local hz = cfg and cfg.markdown_hz or 5
  if not force and hz < 0 then return end

  local now = (vim.uv or vim.loop).hrtime()
  if not force and self._last_markdown_update_ns then
    local interval_ns = 1e9 / hz
    if now - self._last_markdown_update_ns < interval_ns then return end
  end

  local end_lnum = vim.api.nvim_buf_line_count(self.bufnr)
  require('cc.md_highlight').update_streaming(self.bufnr, end_lnum)
  self._markdown_revision = self._stream_revision
  self._last_markdown_update_ns = now
end

--- Flush all coalesced text/thinking deltas in one buffer mutation. Tail
--- anchoring is reserved for batches that add lines or change the wrapped
--- screen-row height of the current tail.
---@return boolean flushed
function Output:flush_pending_delta()
  self:_cancel_delta_timer()
  local chunks = self._pending_delta_chunks
  if not chunks or #chunks == 0 then return false end

  self._pending_delta_chunks = {}
  self._pending_delta_kind = nil
  local text = table.concat(chunks)
  local was_following = self:_is_following_tail()
  local has_newline = text:find('\n', 1, true) ~= nil
  local before_height = not has_newline and was_following and self:_tail_text_height() or nil

  self:_append_to_last_line(text, { anchor_tail = false })
  self._stream_revision = self._stream_revision + 1
  self:_maybe_update_streaming_markdown(false)

  local wrap_changed = false
  if not has_newline and was_following and before_height ~= nil then
    local after_height = self:_tail_text_height()
    wrap_changed = after_height ~= nil and after_height ~= before_height
  end
  if was_following and (has_newline or wrap_changed) then
    self:_follow_tail()
  end
  return true
end

--- Returns true if the user is "following the tail" — i.e. the output
--- window is showing this buffer and its cursor is on the last line.
--- Returns true if no window currently shows the buffer (so background
--- streaming defaults to follow-mode until a window appears).
function Output:_is_following_tail()
  if not self.winid or not vim.api.nvim_win_is_valid(self.winid) then
    return true
  end
  if vim.api.nvim_win_get_buf(self.winid) ~= self.bufnr then
    return true
  end
  local cursor_row = vim.api.nvim_win_get_cursor(self.winid)[1]
  local line_count = vim.api.nvim_buf_line_count(self.bufnr)
  if cursor_row >= line_count then return true end
  -- Redraw moves a cursor inside a closed tail fold to its header. It is
  -- still on the final visible row, even though its buffer line is earlier.
  return vim.api.nvim_win_call(self.winid, function()
    return vim.fn.foldclosedend(cursor_row) == line_count
  end)
end

--- Public: whether the output is following its tail (see _is_following_tail).
---@return boolean
function Output:is_following_tail()
  return self:_is_following_tail()
end

--- Public: force-activate tail mode by moving the cursor to the last
--- line of the output window. Callers use this to guarantee subsequent
--- appends follow the tail even if the user had scrolled up.
function Output:follow_tail()
  self:_follow_tail()
end

--- Advance cursor to the new last line and anchor the view to the bottom.
---
--- `G` alone scrolls "just enough" to keep the cursor visible — with the
--- cursor previously on the bottom screen row, an append shifts topline by
--- one *buffer* line regardless of whether neighboring lines wrap, leaving
--- a gap between the cursor and the bottom edge. The drift is permanent
--- across subsequent appends. `Gzb` re-anchors. `zb` may still leave an
--- unavoidable gap when the surrounding content's wrap layout doesn't sum
--- to exactly winheight, but that's a fundamental layout constraint, not
--- the kind of permanent topline drift that produces "snap to top/middle".
---
--- The other half of the fix lives in `_with_tail_anchor`: in-place mutations
--- to lines *above* the cursor (tool header summaries, elapsed-time updates)
--- change the screen layout without growing the buffer, and previously had
--- no path back through `_follow_tail` — the view was left misanchored until
--- the next append.
function Output:_follow_tail()
  if not self.winid or not vim.api.nvim_win_is_valid(self.winid) then
    return
  end
  if vim.api.nvim_win_get_buf(self.winid) ~= self.bufnr then
    return
  end
  pcall(vim.api.nvim_win_call, self.winid, function()
    vim.cmd('normal! Gzb')
  end)
end

--- Run an in-place buffer mutation that may change a line's *wrap row count*
--- (e.g. updating a tool header to include a summary or elapsed timer).
--- Such mutations don't grow the buffer, but if the modified line ends up
--- wrapping to more screen rows, the viewport's anchor drifts under the
--- cursor. Wrap the mutation so we re-anchor to the tail when we were
--- already following it.
---
--- Pass `lnum` when the mutation rewrites that one line: the view is then
--- re-anchored only if the line's screen height changed, as
--- flush_pending_delta does for the tail. A timer tick that keeps the
--- header on the same rows, or rewrites one inside a closed fold, leaves
--- the view alone.
---@param mutate fun()
---@param lnum integer? the single line the mutation rewrites
function Output:_with_tail_anchor(mutate, lnum)
  local was_following = self:_is_following_tail()
  local before = was_following and lnum and self:_line_text_height(lnum) or nil
  mutate()
  if not was_following then return end
  if before ~= nil and self:_line_text_height(lnum) == before then return end
  self:_follow_tail()
end

--- Screen rows line `lnum` takes in the output window (a closed fold
--- counts once), or nil when the window doesn't show this buffer.
---@param lnum integer 1-indexed
---@return integer?
function Output:_line_text_height(lnum)
  if not self.winid or not vim.api.nvim_win_is_valid(self.winid) then return nil end
  if vim.api.nvim_win_get_buf(self.winid) ~= self.bufnr then return nil end
  local ok, height = pcall(vim.api.nvim_win_text_height, self.winid, {
    start_row = lnum - 1,
    end_row = lnum - 1,
  })
  if not ok or type(height) ~= 'table' then return nil end
  return height.all
end

--- Agent text starts at `lnum`. The first text after a turn's last tool call
--- is the start of its last message; later text blocks belong to it. Kept as
--- a line number while the turn streams.
---@param lnum integer 1-indexed
function Output:_note_message_text(lnum)
  self._message_candidate = self._message_candidate or lnum
end

--- A tool call follows: the text before it was not the turn's last message.
function Output:_drop_message_candidate()
  self._message_candidate = nil
end

--- The turn is over: its last message (if it had one) gets its own mark and
--- becomes the jump target. A turn without text gets no mark and leaves the
--- previous target in place.
---@return boolean committed
function Output:commit_last_message()
  local lnum = self._message_candidate
  if not lnum then return false end
  self._message_candidate = nil
  if lnum > vim.api.nvim_buf_line_count(self.bufnr) then return false end
  self._last_message = vim.api.nvim_buf_set_extmark(self.bufnr, LAST_MESSAGE_NS, lnum - 1, 0, {})
  return true
end

--- First lines of every finished turn's last agent message, ascending.
---@return integer[] lnums 1-indexed
function Output:message_lnums()
  if not (self.bufnr > 0 and vim.api.nvim_buf_is_valid(self.bufnr)) then return {} end
  local lnums = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(self.bufnr, LAST_MESSAGE_NS, 0, -1, {})) do
    lnums[#lnums + 1] = mark[2] + 1
  end
  return lnums
end

--- First line of the latest finished turn's last agent message.
---@return integer? lnum 1-indexed
function Output:last_message_lnum()
  if not self._last_message or not vim.api.nvim_buf_is_valid(self.bufnr) then return nil end
  local pos = vim.api.nvim_buf_get_extmark_by_id(self.bufnr, LAST_MESSAGE_NS, self._last_message, {})
  return pos[1] and pos[1] + 1 or nil
end

--- The window showing this output buffer, if any.
---@return integer?
function Output:visible_window()
  if self.winid and vim.api.nvim_win_is_valid(self.winid)
      and vim.api.nvim_win_get_buf(self.winid) == self.bufnr then
    return self.winid
  end
  return nil
end

--- Put the cursor on the first line of the last agent message and scroll it
--- to the top of the window. A line inside a closed fold lands on the fold.
--- With no window showing the buffer, `inst`'s saved output view becomes that
--- position instead, so the view restored on reopen already shows it.
---@param inst cc.Instance?
---@return boolean jumped false when there is no message or nowhere to jump
function Output:jump_to_last_message(inst)
  local lnum = self:last_message_lnum()
  if not lnum then return false end
  return self:_jump_to_message(lnum, inst)
end

--- Step to the nearest turn's last agent message below (`dir` 1) or above
--- (`dir` -1) the cursor, landing like `jump_to_last_message`. A cursor in a
--- closed fold searches from the fold's end or start, so the fold never
--- traps it. With the output hidden, the saved view's line is the cursor.
---@param dir 1|-1
---@param inst cc.Instance?
---@return boolean jumped false when there is no message in that direction
function Output:jump_to_adjacent_message(dir, inst)
  local winid = self:visible_window()
  local from
  if winid then
    vim.api.nvim_win_call(winid, function()
      local cursor = vim.fn.line('.')
      local edge = dir > 0 and vim.fn.foldclosedend(cursor) or vim.fn.foldclosed(cursor)
      from = edge ~= -1 and edge or cursor
    end)
  elseif inst and inst.saved_output_view then
    from = inst.saved_output_view.lnum
  else
    return false
  end
  local lnums = self:message_lnums()
  local first, last, step = 1, #lnums, 1
  if dir < 0 then first, last, step = #lnums, 1, -1 end
  for i = first, last, step do
    local lnum = lnums[i]
    if (dir > 0 and lnum > from) or (dir < 0 and lnum < from) then
      return self:_jump_to_message(lnum, inst)
    end
  end
  return false
end

--- Put the cursor on `lnum` (or the closed fold holding it) and scroll it to
--- the top of the window, or write that view into `inst`'s saved view when
--- no window shows the buffer.
---@param lnum integer
---@param inst cc.Instance?
---@return boolean jumped
function Output:_jump_to_message(lnum, inst)
  local winid = self:visible_window()
  if winid then
    pcall(vim.api.nvim_win_call, winid, function()
      local closed = vim.fn.foldclosed(lnum)
      vim.api.nvim_win_set_cursor(winid, { closed ~= -1 and closed or lnum, 0 })
      vim.cmd('normal! zt')
    end)
    return true
  end
  if not inst then return false end
  inst.saved_output_view = {
    lnum = lnum, col = 0, coladd = 0, curswant = 0,
    topline = lnum, topfill = 0, leftcol = 0, skipcol = 0,
  }
  inst.saved_output_following_tail = false
  return true
end

--- A turn finished and its closing lines are rendered. Its last message
--- becomes the jump target and, with `jump_to_last_message_on_turn_end`, the
--- cursor moves there if the view is tailing. Hidden output counts as tailing
--- unless it was scrolled away from the tail when it was hidden.
---@param inst cc.Instance?
function Output:on_turn_finished(inst)
  if not self:commit_last_message() then return end
  if not require('cc.config').options.jump_to_last_message_on_turn_end then return end
  local tailing
  if self:visible_window() then
    tailing = self:_is_following_tail()
  else
    tailing = not (inst and inst.saved_output_following_tail == false)
  end
  if tailing then self:jump_to_last_message(inst) end
end

--- Render a user turn header + content.
---@param text string
function Output:render_user_turn(text)
  self:flush_pending_delta()
  local config = require('cc.config').options
  local highlight_user = config.markdown_highlight and config.markdown_highlight.user
  local is_continuation = (self.last_turn_role == 'user')
  self.last_turn_role = 'user'
  self.turn = nil
  self:commit_last_message()

  if is_continuation then
    -- Consecutive user turn: append content under the existing fold.
    local content_lines = { '' }
    local content_levels = { 1 }
    for _, l in ipairs(vim.split(text, '\n', { plain = true })) do
      table.insert(content_lines, '  ' .. l)
      table.insert(content_levels, 1)
    end
    local first_lnum = self:_append(content_lines, content_levels, false)
    if highlight_user and #content_lines > 1 then
      -- Skip the leading blank separator at content_lines[1].
      require('cc.md_highlight').add_range(self.bufnr,
        first_lnum + 1, first_lnum + #content_lines - 1)
    end
    return
  end

  -- Blank separator (may be collapsed if buffer already ends with blank).
  self:_append({ '' }, { 0 }, false)
  -- Header line (is_header skips blank-line collapsing and registers caret).
  local header_lnum = self:_append({ 'User:' }, { '>1' }, true)

  local content_lines = {}
  local content_levels = {}
  for _, l in ipairs(vim.split(text, '\n', { plain = true })) do
    table.insert(content_lines, '  ' .. l)
    table.insert(content_levels, 1)
  end
  if #content_lines > 0 then
    local first_lnum = self:_append(content_lines, content_levels, false)
    if highlight_user then
      require('cc.md_highlight').add_range(self.bufnr,
        first_lnum, first_lnum + #content_lines - 1)
    end
  end
end

--- Start an assistant turn (header only; content streams in).
---@return integer header_lnum
function Output:begin_assistant_turn()
  self:flush_pending_delta()
  local is_continuation = (self.last_turn_role == 'agent')
  self.last_turn_role = 'agent'
  self.streaming_block_type = nil
  self.streaming_tool_id = nil
  self.agent_end_lnum = nil

  if is_continuation and self.agent_header_lnum then
    -- Consecutive agent turn: skip the header, stay inside existing fold.
    -- The separator is turn-level; a later tool call pulls it into the
    -- turn's tool group.
    self:_mark_trail(self:_append({ '' }, { 1 }, false))
    return self.agent_header_lnum
  end
  self.turn = { tool_ids = {} }

  -- Blank separator (may be collapsed if buffer already ends with blank).
  self:_append({ '' }, { 0 }, false)
  -- Header line (is_header skips blank-line collapsing and registers caret).
  local header_lnum = self:_append({ 'Agent:' }, { '>1' }, true)
  self.agent_header_lnum = header_lnum
  return header_lnum
end

--- Mark the end of the current assistant turn. Records the tail line as the
--- anchor for the upcoming result/cost line, so that if the buffer tail moves
--- past this point (e.g. user submits a new message before the result lands),
--- the cost line still renders at the end of this agent turn rather than
--- inside the next fold.
function Output:end_assistant_turn()
  self:flush_pending_delta()
  local bufnr = self:ensure_buffer()
  self.agent_end_lnum = vim.api.nvim_buf_line_count(bufnr)
end

--- Content block started (text, thinking, or tool_use).
---@param block table
function Output:on_content_block_start(block)
  self:flush_pending_delta()
  local config = require('cc.config').options
  local highlight_agent = config.markdown_highlight and config.markdown_highlight.agent
  if block.type == 'text' then
    local lnum = self:_append({ '  ' }, { 1 }, false)
    self:_mark_trail(lnum)
    self:_note_message_text(lnum)
    self.streaming_block_type = 'text'
    self.streaming_prose_start_lnum = lnum
    self._stream_revision = 0
    self._markdown_revision = 0
    self._last_markdown_update_ns = nil
    if highlight_agent then
      require('cc.md_highlight').begin_streaming(self.bufnr, lnum)
    end
  elseif block.type == 'thinking' then
    if config.show_thinking then
      local lnum = self:_append({ '  ∴ Thinking... ' }, { 1 }, false)
      self:_mark_trail(lnum)
      self.streaming_block_type = 'thinking'
      self.streaming_prose_start_lnum = lnum
      self._stream_revision = 0
      self._markdown_revision = 0
      self._last_markdown_update_ns = nil
      if highlight_agent then
        require('cc.md_highlight').begin_streaming(self.bufnr, lnum)
      end
    else
      self.streaming_block_type = 'thinking_hidden'
    end
  elseif block.type == 'tool_use' then
    self:_drop_message_candidate()
    local turn = self:_prepare_turn_tool()
    local lone = turn.group == nil
    local indent = TOOL_INDENT + (lone and 0 or GROUP_INDENT)
    local depth = lone and LONE_TOOL_DEPTH or TOOL_DEPTH
    local icon = require('cc.icons').for_tool(block.name or '')
    local header_text = string.rep(' ', indent) .. icon .. ' ' .. display_tool_name(block.name) .. ':'
    local header_lnum = self:_append({ header_text }, { '>' .. depth }, true)
    self.streaming_block_type = 'tool_use'
    self.streaming_tool_id = block.id
    local state = M._buf_state[self.bufnr]
    state.tool_blocks[block.id or ''] = {
      bufnr = self.bufnr,
      tool_use_id = block.id or '',
      tool_name = block.name,
      header_lnum = header_lnum,
      input_rendered = false,
      depth = depth,
      indent = indent,
    }
    table.insert(turn.tool_ids, block.id or '')
    if turn.group then
      turn.group.count = #turn.tool_ids
      self:_update_tool_group_header(turn.group)
    end
  end
end

--- Record a just-finished thinking block that produced no text, so a tool
--- group can drop its bare "∴ Thinking..." line.
---@param start_lnum integer first line of the thinking block
function Output:_note_empty_thinking(start_lnum)
  local bufnr = self.bufnr
  local lines = vim.api.nvim_buf_get_lines(bufnr, start_lnum - 1, -1, false)
  local body = table.concat(lines, '\n'):gsub('^%s*∴ Thinking%.%.%.', '')
  if vim.trim(body) == '' then
    M._buf_state[bufnr].empty_thinking[start_lnum] = true
  end
end

--- The current agent turn's tool bookkeeping, created on first use.
---@return cc.OutputTurn
function Output:_current_turn()
  self.turn = self.turn or { tool_ids = {} }
  return self.turn
end

--- Remember where turn-level content after the latest tool call begins, so
--- the next call in this turn can pull it into the group.
---@param lnum integer
function Output:_mark_trail(lnum)
  local turn = self.turn
  if turn and #turn.tool_ids > 0 and not turn.trail_start then
    turn.trail_start = lnum
  end
end

--- Whether the next turn-level line sits inside the turn's tool group: the
--- group exists and nothing has been appended at turn level since its last
--- call (permission prompts and hooks for that call belong to the group).
---@return boolean
function Output:_in_tool_group()
  local turn = self.turn
  return turn ~= nil and turn.group ~= nil and turn.trail_start == nil
end

--- Make room for the next top-level tool call and return the turn. The
--- first call renders ungrouped. The second creates the group over
--- everything from the start of the turn; later calls pull in whatever
--- turn-level content followed the previous call. Blank separators may be
--- collapsed by _append if the buffer already ends with a blank.
---@return cc.OutputTurn
function Output:_prepare_turn_tool()
  local turn = self:_current_turn()
  if #turn.tool_ids == 0 then
    self:_append({ '' }, { 1 }, false)
    return turn
  end
  if not turn.group then
    local first = (self.agent_header_lnum or 0) + 1
    local group = { header_lnum = first, count = #turn.tool_ids, tool_ids = turn.tool_ids }
    self:_absorb_into_group(first, group)
    table.insert(M._buf_state[self.bufnr].tool_groups, group)
    turn.group = group
  elseif turn.trail_start then
    self:_absorb_into_group(turn.trail_start)
  end
  turn.trail_start = nil
  self:_append({ '' }, { TOOL_GROUP_DEPTH }, false)
  return turn
end

--- Move lines `first`..end of buffer into the turn's tool group: every line
--- goes one fold level deeper (a lone tool's tree reaches its grouped depth)
--- and indents two more columns. Empty "∴ Thinking..." lines are dropped, along with blanks
--- they leave doubled or leading. When `group` is given, its header is
--- inserted at `first` (the group is being created).
---
--- Agent prose (level-1 lines) keeps its text and gets the extra indent as
--- inline virtual text: markdown would read four leading spaces as a code
--- block, and re-slicing the markdown regions per row made every later
--- parse slow. Other lines are rewritten in place: headers through _set_line
--- (see there), the rest by inserting two spaces at column 0 with
--- nvim_buf_set_text, which moves highlight extmarks with the text. Fold
--- levels are recorded first so each rewrite's incremental fold update
--- already sees the final tree; unchanged lines are rewritten with the same
--- text for the same reason.
---@param first integer 1-indexed
---@param group cc.OutputToolGroup? new group whose header to insert
function Output:_absorb_into_group(first, group)
  self:flush_pending_delta()
  local bufnr = self.bufnr
  local state = M._buf_state[bufnr]
  self:_with_tail_anchor(function()
    local last = vim.api.nvim_buf_line_count(bufnr)
    if first > last then first = last + 1 end

    -- Drop empty thinking and the blanks it would leave doubled; a new
    -- group also sheds blanks between its header and its first content.
    local texts = vim.api.nvim_buf_get_lines(bufnr, first - 1, last, false)
    local prev_blank = group ~= nil
      or vim.trim(vim.api.nvim_buf_get_lines(bufnr, first - 2, first - 1, false)[1] or 'x') == ''
    local drop = {}
    for i, text in ipairs(texts) do
      local lnum = first + i - 1
      local turn_level = state.fold_levels[lnum] == 1
      if turn_level and state.empty_thinking[lnum] then
        drop[#drop + 1] = lnum
      elseif turn_level and vim.trim(text) == '' then
        if prev_blank then drop[#drop + 1] = lnum end
        prev_blank = true
      else
        prev_blank = false
      end
    end
    for i = #drop, 1, -1 do self:_delete_line(drop[i]) end
    last = vim.api.nvim_buf_line_count(bufnr)

    local prose = {}
    for lnum = first, last do
      local fl = state.fold_levels[lnum]
      if fl == 1 then prose[lnum] = true end
      if type(fl) == 'string' then
        state.fold_levels[lnum] = '>' .. (fold_depth(fl) + 1)
      else
        state.fold_levels[lnum] = (fl or 1) + 1
      end
    end
    for _, h in ipairs(state.pending_fold_closes or {}) do
      if h.lnum >= first and h.lnum <= last then
        h.depth = fold_depth(state.fold_levels[h.lnum])
      end
    end
    for _, meta in pairs(state.tool_blocks) do
      if meta.header_lnum and meta.header_lnum >= first and meta.header_lnum <= last then
        meta.indent = (meta.indent or TOOL_INDENT) + GROUP_INDENT
        meta.depth = (meta.depth or LONE_TOOL_DEPTH) + 1
      end
    end

    if group then
      self:_insert_lines(first, { tool_group_header(group.count + 1) },
        { '>' .. TOOL_GROUP_DEPTH }, true)
      group.header_lnum = first
      local shifted = {}
      for lnum in pairs(prose) do shifted[lnum + 1] = true end
      prose = shifted
      first, last = first + 1, last + 1
    end

    local pad = string.rep(' ', GROUP_INDENT)
    vim.bo[bufnr].modifiable = true
    for lnum = first, last do
      local text = vim.api.nvim_buf_get_lines(bufnr, lnum - 1, lnum, false)[1] or ''
      if text == '' or prose[lnum] then
        -- Unchanged text, but the rewrite re-evaluates the new fold level.
        vim.fn.setbufline(bufnr, lnum, text)
        if text ~= '' then
          vim.api.nvim_buf_set_extmark(bufnr, NS_GROUP_INDENT, lnum - 1, 0, {
            virt_text = { { pad } },
            virt_text_pos = 'inline',
            right_gravity = false,
          })
        end
      elseif type(state.fold_levels[lnum]) == 'string' then
        vim.fn.setbufline(bufnr, lnum, pad .. text)
      else
        vim.api.nvim_buf_set_text(bufnr, lnum - 1, 0, lnum - 1, 0, { pad })
      end
    end
    vim.bo[bufnr].modifiable = false
  end)
  M._flush_pending_fold_closes(bufnr)
  M.refresh_carets(bufnr)
end

--- Rewrite a group header with its current count.
---@param group cc.OutputToolGroup
function Output:_update_tool_group_header(group)
  local bufnr = self.bufnr
  if group.header_lnum > vim.api.nvim_buf_line_count(bufnr) then return end
  self:_with_tail_anchor(function()
    -- In-place rewrite of a fold header: see Output:_set_line.
    self:_set_line(group.header_lnum, tool_group_header(group.count))
  end, group.header_lnum)
  M.refresh_caret(bufnr, group.header_lnum)
end

--- Called on text_delta / thinking_delta within a text/thinking block.
---@param kind string 'text' | 'thinking'
---@param chunk string
function Output:on_delta(kind, chunk)
  local streaming = false
  if kind == 'text' and self.streaming_block_type == 'text' then
    streaming = true
  elseif kind == 'thinking' and self.streaming_block_type == 'thinking' then
    streaming = true
  end
  if not streaming then return end
  if self._pending_delta_kind and self._pending_delta_kind ~= kind then
    self:flush_pending_delta()
  end
  self._pending_delta_kind = kind
  table.insert(self._pending_delta_chunks, chunk)
  self:_schedule_delta_flush()
end

--- Called when a content block completes. Renders tool input summary.
---@param block table
---@param opts table? { historical = boolean } skip the live-timer suffix when
---  replaying a transcript on session resume.
function Output:on_content_block_stop(block, opts)
  opts = opts or {}
  self:flush_pending_delta()
  if block and (block.type == 'text' or block.type == 'thinking')
      and self.streaming_prose_start_lnum then
    -- Always catch Markdown up at the block boundary. With a negative
    -- streaming.markdown_hz this is the block's only highlight pass.
    self:_maybe_update_streaming_markdown(true)
    require('cc.md_highlight').end_streaming(self.bufnr)
    if block.type == 'thinking' then
      self:_note_empty_thinking(self.streaming_prose_start_lnum)
    end
    self.streaming_prose_start_lnum = nil
  end
  if block and block.type == 'tool_use' then
    local state = M._buf_state[self.bufnr]
    local meta = state.tool_blocks[block.id or '']
    if meta then meta.input = block.input end
    -- Rewrite the header with the summary (no timer suffix).
    local summary = require('cc.output.tool_body').summarize_tool_input(block.name, block.input)
    self:_update_tool_header_summary(meta and meta.header_lnum or nil,
      block.name, summary, meta and meta.indent)
    -- Live path: re-layer the timer suffix that the rewrite above stripped,
    -- so the (icon + duration) pair never disappears between content_block_stop
    -- and the next 1-second tick.
    if not opts.historical and meta and self._tool_timers
        and self._tool_timers[block.id or ''] then
      local rec = self._tool_timers[block.id or '']
      local uv = vim.uv or vim.loop
      self:update_tool_elapsed(block.id, (uv.now() - rec.start_ms) / 1000)
    end
    -- Render the full input inside the tool fold (multi-line if needed)
    if meta and not meta.input_rendered then
      local last_lnum = self:_render_tool_input(block.name, block.input, nil, meta)
      meta.input_rendered = true
      meta.input_end_lnum = last_lnum or meta.header_lnum
      -- If a tool_result for this tool arrived during streaming (race: client
      -- finished the tool while Claude was still streaming the next tool_use),
      -- flush it now so Output: lands right after this tool's input.
      if state.pending_results then
        local pending = state.pending_results[block.id or '']
        if pending then
          state.pending_results[block.id or ''] = nil
          self:_render_tool_result_for(meta, pending.content, pending.is_error)
        end
      end
      -- Same race for subagent activity: the subagent may start emitting
      -- before the parent Agent block's content_block_stop lands.
      if state.pending_subagent then
        local queued = state.pending_subagent[block.id or '']
        if queued then
          state.pending_subagent[block.id or ''] = nil
          for _, item in ipairs(queued) do
            self[item.method](self, unpack(item.args))
          end
        end
      end
    end
  end
  self.streaming_block_type = nil
  self.streaming_tool_id = nil
end

--- Rewrite a tool header line with the summary. The timer suffix
--- (" <icon> [timeout Ns] (Ns)") is owned exclusively by update_tool_elapsed
--- and layered on top of this base text.
---@param lnum integer?
---@param tool_name string
---@param summary string?
---@param indent integer? header indent in columns (default ungrouped top-level)
function Output:_update_tool_header_summary(lnum, tool_name, summary, indent)
  if not lnum then return end
  local bufnr = self.bufnr
  if lnum > vim.api.nvim_buf_line_count(bufnr) then return end
  self:_with_tail_anchor(function()
    local icon = require('cc.icons').for_tool(tool_name)
    local new_text = string.rep(' ', indent or TOOL_INDENT) .. icon .. ' ' .. display_tool_name(tool_name) .. ':'
    if summary and summary ~= '' and not require('cc.output.tool_body').SUMMARY_FOLD_ONLY[tool_name] then
      new_text = new_text .. ' ' .. summary
    end
    self:_set_line(lnum, new_text)
  end, lnum)
  M.refresh_caret(bufnr, lnum)
end

---@class cc.OutputToolInputBody
---@field lines string[] body lines, already indented under the header
---@field levels integer[] fold level per line
---@field snippets table[]? Tree-sitter fragments to highlight once written
---@field diff_marks {idx: integer, col: integer, end_col: integer?, hl: string}[]?
---  diff highlight spans, columns relative to the unpadded body line
---@field extra_indent integer columns added in front of each body line

--- Build the input body shown inside a tool fold, laid out for `meta`'s
--- depth and indent. Nothing is written.
---@param tool_name string
---@param input table?
---@param meta {depth: integer?, indent: integer?}? owning tool
---@return cc.OutputToolInputBody?
function Output:_tool_input_body(tool_name, input, meta)
  if not input then return nil end
  local depth = meta and meta.depth or TOOL_DEPTH
  local indent = meta and meta.indent or TOOL_INDENT
  local config = require('cc.config').options
  local body_lines, snippets, marks
  if type(config.tool_input_format) == 'function' then
    local ok, result = pcall(config.tool_input_format, tool_name, input)
    if ok and type(result) == 'string' then
      body_lines = vim.split(result, '\n', { plain = true })
    end
  end
  if not body_lines then
    local body = require('cc.output.tool_body').default_tool_body(tool_name, input)
    if type(body) == 'table' and body.lines then
      body_lines = body.lines
      snippets = body.snippets
      marks = body.diff_marks
    else
      body_lines = body
    end
  end
  if not body_lines or #body_lines == 0 then return nil end

  local lines = {}
  local levels = {}
  -- Diff renderers (Edit/MultiEdit/Write) already emit their own indentation
  -- via the cc.diff module; other bodies get a 4-space indent. Both forms
  -- are laid out for an ungrouped top-level tool (header indent 2) and shift
  -- right with the header: by 2 inside a tool group, further when nested in
  -- a subagent Activity section.
  local pre_indented = tool_name == 'Edit' or tool_name == 'MultiEdit' or tool_name == 'Write'
  local nested_indent = indent - TOOL_INDENT
  local extra_indent = (pre_indented and 0 or 4) + nested_indent
  local pad = string.rep(' ', extra_indent)
  for _, l in ipairs(body_lines) do
    table.insert(lines, pad .. l)
    table.insert(levels, depth)
  end
  return {
    lines = lines, levels = levels, snippets = snippets, diff_marks = marks,
    extra_indent = extra_indent,
  }
end

--- Highlight a written input body: diff lines, then code snippets.
---@param body cc.OutputToolInputBody
---@param first_lnum integer 1-indexed line holding body.lines[1]
function Output:_highlight_input_body(body, first_lnum)
  -- Extmarks on the body's own rows. Buffer-wide syntax matches on the diff
  -- indent also painted prose list items nested to the same column. They
  -- sit below the code snippets (priority 110), so code keeps its colors
  -- on the diff background.
  for _, m in ipairs(body.diff_marks or {}) do
    local line = body.lines[m.idx + 1]
    if line then
      pcall(vim.api.nvim_buf_set_extmark, self.bufnr, NS_DIFF, first_lnum - 1 + m.idx,
        body.extra_indent + m.col, {
          end_col = m.end_col and body.extra_indent + m.end_col or #line,
          hl_group = m.hl,
          priority = 105,
        })
    end
  end
  if not body.snippets or #body.snippets == 0 then return end
  local tshl = require('cc.tshl')
  for _, snip in ipairs(body.snippets) do
    local frag = snip.fragment
    if frag and frag.text and frag.row_map then
      local row_map = {}
      for i, m in ipairs(frag.row_map) do
        row_map[i] = {
          row = (first_lnum - 1) + m.body_idx,
          col_offset = body.extra_indent + m.col_offset,
        }
      end
      pcall(tshl.apply_fragment, self.bufnr, snip.lang, frag.text, row_map)
    end
  end
end

--- Render tool input block inside the tool fold (below the tool header).
--- When insert_lnum is provided, insert there instead of appending. This is
--- used by providers whose start event omits input that arrives on completion.
---@param tool_name string
---@param input table?
---@param insert_lnum integer?
---@param meta cc.OutputToolBlock? owning tool: its depth and indent place the body
---@return integer? last_lnum 1-indexed last line written, or nil if nothing rendered
function Output:_render_tool_input(tool_name, input, insert_lnum, meta)
  local body = self:_tool_input_body(tool_name, input, meta)
  if not body then return nil end
  local first_lnum
  if insert_lnum then
    self:_insert_lines(insert_lnum, body.lines, body.levels, false)
    first_lnum = insert_lnum
  else
    first_lnum = self:_append(body.lines, body.levels, false)
  end
  self:_highlight_input_body(body, first_lnum)
  return first_lnum + #body.lines - 1
end

--- Update the summary/input for a tool whose start event carried no body.
--- The completed input is inserted beneath the existing live header, keeping
--- its timer and fold identity intact.
---@param tool_use_id string
---@param input table?
function Output:update_tool_input(tool_use_id, input)
  self:flush_pending_delta()
  local state = M._buf_state[self.bufnr]
  local meta = state and state.tool_blocks[tool_use_id]
  if not meta then return end

  meta.input = input
  local summary = require('cc.output.tool_body').summarize_tool_input(meta.tool_name, input)
  self:_update_tool_header_summary(meta.header_lnum, meta.tool_name, summary, meta.indent)

  -- This API intentionally fills an input body that was empty at start. Do
  -- not duplicate or rewrite an input body a provider already rendered.
  if meta.input_rendered and meta.input_end_lnum == meta.header_lnum then
    local last_lnum = self:_render_tool_input(meta.tool_name, input, meta.header_lnum + 1, meta)
    meta.input_end_lnum = last_lnum or meta.header_lnum
  end
end

--- Render a tool_result block (from a user-type NDJSON message).
--- Places a "▾ Output:" sub-header (fold level >4) and the content (level 4)
--- right after the owning tool's input block. If the input hasn't rendered
--- yet (streaming race: client finished the tool before Claude's
--- content_block_stop fired), defer until on_content_block_stop flushes it.
---@param tool_use_id string
---@param content string|table
---@param is_error boolean?
function Output:render_tool_result(tool_use_id, content, is_error)
  self:flush_pending_delta()
  local state = M._buf_state[self.bufnr]
  local meta = state.tool_blocks[tool_use_id]
  if not meta then
    -- Tool not tracked (rare); drop.
    return
  end
  if not meta.input_rendered then
    state.pending_results = state.pending_results or {}
    state.pending_results[tool_use_id] = { content = content, is_error = is_error }
    return
  end
  self:_render_tool_result_for(meta, content, is_error)
end

--- Actually render the Output:/Error: block for a tool, inserting at the
--- line right after the tool's input. Shifts later tool headers down as
--- needed via _insert_lines.
---@param meta cc.OutputToolBlock
---@param content string|table
---@param is_error boolean?
---@param label string? fold label (default "Output:" / "Error:")
function Output:_render_tool_result_for(meta, content, is_error, label)
  if meta and meta.tool_use_id then
    self:stop_tool_timer(meta.tool_use_id)
  end
  local text_parts = {}
  if type(content) == 'string' then
    table.insert(text_parts, content)
  elseif type(content) == 'table' then
    for _, blk in ipairs(content) do
      if type(blk) == 'table' and blk.type == 'text' and blk.text then
        table.insert(text_parts, blk.text)
      elseif type(blk) == 'table' and blk.type == 'image' then
        table.insert(text_parts, '[image]')
      end
    end
  end
  local text = table.concat(text_parts, '\n')

  local config = require('cc.config').options
  local max_lines = config.max_tool_result_lines or 50
  local all_lines = vim.split(text, '\n', { plain = true })
  local display_lines = all_lines
  local truncated = false
  if #all_lines > max_lines then
    display_lines = {}
    for i = 1, max_lines do table.insert(display_lines, all_lines[i]) end
    truncated = true
  end

  -- "Output:" folds one level below its tool, indented 2 past the tool
  -- header, with content 2 further.
  local depth = meta.depth or TOOL_DEPTH
  local indent = meta.indent or TOOL_INDENT
  local head_pad = string.rep(' ', indent + 2)
  local body_pad = string.rep(' ', indent + 4)
  local lines = { head_pad .. (label or (is_error and 'Error:' or 'Output:')) }
  local levels = { '>' .. (depth + 1) }
  -- Skip rendering content lines when the result is empty; otherwise
  -- vim.split('', '\n') yields {''} and we'd append a 6-space "blank"
  -- line that creates inconsistent visual spacing between tool blocks.
  if not (#display_lines == 1 and display_lines[1] == '') then
    for _, l in ipairs(display_lines) do
      table.insert(lines, body_pad .. l)
      table.insert(levels, depth + 1)
    end
  end
  if truncated then
    table.insert(lines, string.format('%s[... %d more lines]', body_pad, #all_lines - max_lines))
    table.insert(levels, depth + 1)
  end

  local bufnr = self.bufnr
  local state = M._buf_state[bufnr]
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local anchor = meta.input_end_lnum or meta.header_lnum or line_count
  -- An Agent tool's own Output: lands below its subagent Activity section.
  local own_section = state.subagents[meta.tool_use_id or '']
  if own_section and own_section.end_lnum > anchor then
    anchor = own_section.end_lnum
  end
  local insertion_point = anchor + 1

  meta.full_result = text
  if insertion_point > line_count then
    local first_lnum = self:_append(lines, levels, true)
    meta.result_header_lnum = first_lnum
  else
    meta.result_header_lnum = insertion_point
    self:_insert_lines(insertion_point, lines, levels, true)
  end
  -- A nested result that lands at the end of its Activity section extends it.
  local parent_section = meta.parent_id and state.subagents[meta.parent_id]
  if parent_section then
    parent_section.end_lnum = math.max(parent_section.end_lnum, insertion_point + #lines - 1)
  end
end

-- ---------------------------------------------------------------------------
-- Subagent activity: nested rendering of a subagent's own tool calls, results,
-- text and thinking under the parent Agent tool block. Driven by NDJSON
-- messages carrying parent_tool_use_id (see router.lua).
--
-- Layout of an ungrouped Agent call (fold depths in brackets). Inside a
-- tool group every line indents 2 more; depths are the same.
--       󰋘 Subagent: <description> 󰔛 42s      [>3] parent tool header
--       prompt: ...                           [3]  parent input
--       Activity:                             [>4] section header (closed by default)
--         󰘳 Bash: Count Lua files 󰔛 0.2s     [>5] nested tool header
--           find . -name '*.lua' | wc -l      [5]  nested input
--           Output:                           [>6] nested result
--             42                              [6]
--         ∴ Thinking... ...                   [4]  nested thinking
--         Found 42 source files               [4]  nested text
--       Output:                               [>4] parent result
-- The folded Activity header shows the most recent item via foldtext, so the
-- live status is visible while collapsed and disappears when opened.
-- ---------------------------------------------------------------------------

local SUBAGENT_STATUS_MAX = 80

--- Truncate a one-line status for the folded Activity header.
---@param s string
---@return string
local function clip_status(s)
  s = vim.trim(s or '')
  if vim.fn.strchars(s) > SUBAGENT_STATUS_MAX then
    return vim.fn.strcharpart(s, 0, SUBAGENT_STATUS_MAX - 1) .. '…'
  end
  return s
end

--- Queue a subagent render call until the parent Agent block's input has
--- rendered. Returns true when queued (caller should return), false when the
--- parent is ready. Messages for an unknown parent are dropped.
---@param parent_id string
---@param method string Output method name to replay
---@param args table
---@return boolean queued
---@return cc.OutputToolBlock? parent
function Output:_defer_subagent(parent_id, method, args)
  local state = M._buf_state[self.bufnr]
  local parent = state and state.tool_blocks[parent_id]
  if not parent then return true, nil end
  if parent.input_rendered then return false, parent end
  state.pending_subagent = state.pending_subagent or {}
  state.pending_subagent[parent_id] = state.pending_subagent[parent_id] or {}
  table.insert(state.pending_subagent[parent_id], { method = method, args = args })
  return true, parent
end

--- Insert lines at the end of a subagent's Activity section, creating the
--- section (header + these lines) on first use so it is never an empty
--- single-line fold. Returns the first inserted content line.
---@param parent cc.OutputToolBlock
---@param lines string[]
---@param levels (string|integer)[]
---@param is_header boolean whether lines[1] is a fold header
---@return cc.OutputSubagent section
---@return integer first_lnum first line of `lines` in the buffer
function Output:_subagent_insert(parent, lines, levels, is_header)
  local bufnr = self:ensure_buffer()
  local state = M._buf_state[bufnr]
  local sub = state.subagents[parent.tool_use_id]
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  if not sub then
    local header_at = (parent.input_end_lnum or parent.header_lnum) + 1
    local all_lines = { string.rep(' ', (parent.indent or TOOL_INDENT) + 2) .. 'Activity:' }
    local all_levels = { '>' .. ((parent.depth or TOOL_DEPTH) + 1) }
    vim.list_extend(all_lines, lines)
    vim.list_extend(all_levels, levels)
    if header_at > line_count then
      header_at = self:_append(all_lines, all_levels, true)
    else
      self:_insert_lines(header_at, all_lines, all_levels, true)
    end
    -- Register carets for nested headers inside the freshly inserted block.
    if is_header then
      state.fold_headers[header_at + 1] = true
    end
    sub = {
      parent_id = parent.tool_use_id,
      header_lnum = header_at,
      end_lnum = header_at + #all_lines - 1,
      tool_count = 0,
      last = nil,
    }
    state.subagents[parent.tool_use_id] = sub
    return sub, header_at + 1
  end
  local at = sub.end_lnum + 1
  if at > line_count then
    at = self:_append(lines, levels, is_header)
  else
    self:_insert_lines(at, lines, levels, is_header)
  end
  sub.end_lnum = math.max(sub.end_lnum, at + #lines - 1)
  return sub, at
end

--- Render a tool call made by a subagent as a nested tool block.
---@param parent_id string parent Agent tool_use_id
---@param block table tool_use content block { id, name, input }
function Output:subagent_tool_use(parent_id, block)
  if type(block) ~= 'table' or not block.id then return end
  local deferred, parent = self:_defer_subagent(parent_id, 'subagent_tool_use', { parent_id, block })
  if deferred or not parent then return end
  self:flush_pending_delta()
  local state = M._buf_state[self.bufnr]
  if state.tool_blocks[block.id] then return end -- duplicate delivery

  local name = block.name or '?'
  local icon = require('cc.icons').for_tool(name)
  local tool_body = require('cc.output.tool_body')
  local depth = (parent.depth or TOOL_DEPTH) + 2
  local indent = (parent.indent or TOOL_INDENT) + 4
  local header = string.rep(' ', indent) .. icon .. ' ' .. display_tool_name(name) .. ':'
  local summary = tool_body.summarize_tool_input(name, block.input)
  if summary and summary ~= '' and not tool_body.SUMMARY_FOLD_ONLY[name] then
    header = header .. ' ' .. summary
  end
  -- Header and input go in with one insert: inserting mid-buffer rebuilds
  -- every line-keyed table, so two inserts did that work twice.
  local body = self:_tool_input_body(name, block.input, { depth = depth, indent = indent })
  local lines, levels = { header }, { '>' .. depth }
  if body then
    vim.list_extend(lines, body.lines)
    vim.list_extend(levels, body.levels)
  end
  local sub, header_lnum = self:_subagent_insert(parent, lines, levels, true)
  local meta = {
    bufnr = self.bufnr,
    tool_use_id = block.id,
    tool_name = name,
    input = block.input,
    header_lnum = header_lnum,
    input_rendered = true,
    input_end_lnum = header_lnum + #lines - 1,
    depth = depth,
    indent = indent,
    parent_id = parent_id,
  }
  state.tool_blocks[block.id] = meta
  if body then self:_highlight_input_body(body, header_lnum + 1) end
  sub.tool_count = sub.tool_count + 1
  sub.last = { kind = 'tool', tool_use_id = block.id }
  self:start_tool_timer(block.id)
end

--- Render the result of a subagent's nested tool call.
---@param parent_id string
---@param tool_use_id string
---@param content string|table
---@param is_error boolean?
function Output:subagent_tool_result(parent_id, tool_use_id, content, is_error)
  local deferred, parent = self:_defer_subagent(parent_id, 'subagent_tool_result',
    { parent_id, tool_use_id, content, is_error })
  if deferred or not parent then return end
  self:flush_pending_delta()
  local state = M._buf_state[self.bufnr]
  local meta = state.tool_blocks[tool_use_id]
  if not meta or meta.parent_id ~= parent_id then return end
  self:_render_tool_result_for(meta, content, is_error)
end

--- Render an advisor_tool_result for a call already shown as a tool block
--- (see cc.output.advisor). The header takes the outcome; readable guidance
--- or a decline reason goes in a fold below it. Encrypted guidance is never
--- shown. Each call resolves once.
---@param tool_use_id string
---@param content table?
function Output:render_advisor_result(tool_use_id, content)
  self:flush_pending_delta()
  local state = M._buf_state[self.bufnr]
  local meta = state and state.tool_blocks[tool_use_id or '']
  if not meta or meta.advisor_resolved then return end
  meta.advisor_resolved = true
  local outcome = require('cc.output.advisor').classify(content)
  if outcome.summary then
    self:_update_tool_header_summary(meta.header_lnum, meta.tool_name, outcome.summary, meta.indent)
  end
  if outcome.text then
    self:_render_tool_result_for(meta, outcome.text, outcome.is_error, outcome.label)
  else
    -- No body: stop the timer here, which also re-adds the duration the
    -- header rewrite above stripped.
    self:stop_tool_timer(tool_use_id)
  end
  -- Unlike client tools, the advisor answers inside the same message, so
  -- no new message start separates the call from the text after it. Add
  -- the blank a continuation would (collapsed if one is already there).
  if not meta.parent_id then
    self:_mark_trail(self:_append({ '' }, { 1 }, false))
  end
end

--- Render the result of an advisor call made inside a subagent.
---@param parent_id string
---@param tool_use_id string
---@param content table?
function Output:subagent_advisor_result(parent_id, tool_use_id, content)
  local deferred, parent = self:_defer_subagent(parent_id, 'subagent_advisor_result',
    { parent_id, tool_use_id, content })
  if deferred or not parent then return end
  local state = M._buf_state[self.bufnr]
  local meta = state.tool_blocks[tool_use_id]
  if not meta or meta.parent_id ~= parent_id then return end
  self:render_advisor_result(tool_use_id, content)
end

--- Render a completed text or thinking block from a subagent.
---@param parent_id string
---@param text string
---@param kind 'text'|'thinking'
function Output:_subagent_prose(parent_id, text, kind)
  if type(text) ~= 'string' or vim.trim(text) == '' then return end
  local deferred, parent = self:_defer_subagent(parent_id, '_subagent_prose', { parent_id, text, kind })
  if deferred or not parent then return end
  self:flush_pending_delta()
  local raw = vim.split(text, '\n', { plain = true })
  -- Trim leading/trailing blank lines so the section stays compact.
  while #raw > 0 and vim.trim(raw[1]) == '' do table.remove(raw, 1) end
  while #raw > 0 and vim.trim(raw[#raw]) == '' do table.remove(raw) end
  if #raw == 0 then return end
  local lines, levels = {}, {}
  local pad = string.rep(' ', (parent.indent or TOOL_INDENT) + 4)
  if kind == 'thinking' then
    table.insert(lines, pad .. '∴ Thinking... ' .. raw[1])
    for i = 2, #raw do table.insert(lines, pad .. raw[i]) end
  else
    for _, l in ipairs(raw) do table.insert(lines, pad .. l) end
  end
  for _ in ipairs(lines) do table.insert(levels, (parent.depth or TOOL_DEPTH) + 1) end
  local sub = self:_subagent_insert(parent, lines, levels, false)
  local first_text = nil
  for _, l in ipairs(raw) do
    if vim.trim(l) ~= '' then first_text = l; break end
  end
  sub.last = { kind = kind, text = clip_status(first_text or '') }
end

--- Render a subagent's text block.
---@param parent_id string
---@param text string
function Output:subagent_text(parent_id, text)
  self:_subagent_prose(parent_id, text, 'text')
end

--- Render a subagent's thinking block (honours config.show_thinking).
---@param parent_id string
---@param text string
function Output:subagent_thinking(parent_id, text)
  if not require('cc.config').options.show_thinking then return end
  self:_subagent_prose(parent_id, text, 'thinking')
end

--- Folded-header status for a tool: its header text with the current
--- elapsed time, so a running tool's live timer (and final duration once
--- done) shows through. The timer comes from metadata: a header hidden in
--- the closed fold isn't rewritten on every tick.
---@param bufnr integer
---@param tool_use_id string?
---@return string? status
local function tool_status(bufnr, tool_use_id)
  local state = M._buf_state[bufnr]
  local meta = state and state.tool_blocks[tool_use_id or '']
  if meta and meta.header_lnum
      and meta.header_lnum <= vim.api.nvim_buf_line_count(bufnr) then
    local line = vim.api.nvim_buf_get_lines(bufnr, meta.header_lnum - 1, meta.header_lnum, false)[1]
    return clip_status(require('cc.output.timers').header_text(meta, line or ''))
  end
  return nil
end

--- Status shown in a folded tool group header: the most recent call still
--- running, as a folded Activity header shows a tool. Nothing once the
--- group's calls have finished.
---@param bufnr integer
---@param header_lnum integer line of the group header
---@return string? status
function M.tool_group_status(bufnr, header_lnum)
  local state = M._buf_state[bufnr]
  if not state or not state.tool_groups then return nil end
  for _, group in ipairs(state.tool_groups) do
    if group.header_lnum == header_lnum then
      for i = #group.tool_ids, 1, -1 do
        local meta = state.tool_blocks[group.tool_ids[i]]
        if meta and meta.running then
          return tool_status(bufnr, group.tool_ids[i])
        end
      end
      return nil
    end
  end
  return nil
end

--- Status shown in a folded "Activity:" header: the most recent nested
--- item. For a tool that is the current header line text (so a running
--- tool's live timer shows through); for prose the first line of text.
---@param bufnr integer
---@param header_lnum integer line of the Activity: header
---@return string? status
function M.subagent_status(bufnr, header_lnum)
  local state = M._buf_state[bufnr]
  if not state or not state.subagents then return nil end
  for _, sub in pairs(state.subagents) do
    if sub.header_lnum == header_lnum then
      local last = sub.last
      if not last then return nil end
      if last.kind == 'tool' then
        return tool_status(bufnr, last.tool_use_id)
      elseif last.kind == 'thinking' then
        return '∴ Thinking...'
      end
      return last.text
    end
  end
  return nil
end

local turn_cost_format_errored = false

--- Render a result line (cost, usage) at the end of a turn.
---@param result table
---@param append_to_tail boolean? bypass the agent-turn anchor
function Output:render_result(result, append_to_tail)
  self:flush_pending_delta()
  self.last_turn_role = nil
  self.turn = nil
  local cfg = require('cc.config').options
  if cfg.show_turn_cost == false then return end
  local text
  if type(cfg.turn_cost_format) == 'function' then
    local ok, ret = pcall(cfg.turn_cost_format, result)
    if ok and (type(ret) == 'string' or ret == nil) then
      text = ret
    elseif not turn_cost_format_errored then
      turn_cost_format_errored = true
      vim.schedule(function()
        vim.notify(
          'cc.nvim turn_cost_format errored; using default. ' .. tostring(ret),
          vim.log.levels.WARN
        )
      end)
    end
  end
  if text == nil then text = require('cc.output.cost').default_format(result) end
  if text == nil or text == '' then return end

  local line = '  ── ' .. text .. ' ──'
  local bufnr = self:ensure_buffer()
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local anchor = not append_to_tail and self.agent_end_lnum or nil
  if anchor and anchor < line_count then
    -- Tail moved past the end of the agent turn (e.g. user submitted again
    -- while the result was in flight). Insert at the agent turn's tail so
    -- the cost line stays associated with the correct turn.
    self:_insert_lines(anchor + 1, { line }, { 0 }, false)
    self.agent_end_lnum = anchor + 1
  else
    self:_append({ line }, { 0 }, false)
    self.agent_end_lnum = vim.api.nvim_buf_line_count(bufnr)
  end
end

M._default_turn_cost_format = require('cc.output.cost').default_format

--- Render an interrupted-turn notice followed by its sanitized timing stamp.
--- Providers must pass timing metadata only: cost and token usage are
--- intentionally unreliable for interrupted turns.
---@param timing { turn_ended_at: integer, turn_elapsed_ms: integer? }
---@param text string? notice text; defaults to 'Interrupted'
function Output:render_interrupted(timing, text)
  self:render_notice(text or 'Interrupted')
  self:render_result({
    turn_ended_at = timing.turn_ended_at,
    turn_elapsed_ms = timing.turn_elapsed_ms or 0,
  }, true)
end

---@param text string
function Output:render_notice(text)
  self:flush_pending_delta()
  self.last_turn_role = nil
  self.turn = nil
  self:_append({ '  ── ' .. text .. ' ──' }, { 0 }, false)
end

---@param tool_name string
---@param input table?
function Output:render_permission_request(tool_name, input)
  self:flush_pending_delta()
  local summary = require('cc.output.tool_body').summarize_tool_input(tool_name, input)
  -- The prompt follows its tool call. Inside a tool group it stays in the
  -- group; otherwise it is turn-level content like before groups existed.
  local in_group = self:_in_tool_group()
  local text = string.rep(' ', TOOL_INDENT + (in_group and GROUP_INDENT or 0))
    .. '⚠ Permission: ' .. tool_name
  if summary ~= '' then
    text = text .. ' — ' .. summary
  end
  local lnum = self:_append({ text }, { in_group and TOOL_GROUP_DEPTH or 1 }, false)
  if not in_group then self:_mark_trail(lnum) end
end

--- Input of a rendered tool call (top-level once its block stops streaming,
--- subagent as soon as it renders).
---@param tool_use_id string?
---@return table?
function Output:tool_input(tool_use_id)
  local state = M._buf_state[self.bufnr]
  local meta = state and tool_use_id and state.tool_blocks[tool_use_id]
  return meta and meta.input or nil
end

--- Card for a tool call the auto-mode classifier blocked: header like a
--- permission prompt, then the classifier's reason. The outcome rewrites the
--- header (render_permission_outcome with kind 'denial').
---@param tool_name string
---@param input table?
---@param reason string?
function Output:render_permission_denial(tool_name, input, reason)
  self:flush_pending_delta()
  local summary = require('cc.output.tool_body').summarize_tool_input(tool_name, input)
  local in_group = self:_in_tool_group()
  local pad = string.rep(' ', TOOL_INDENT + (in_group and GROUP_INDENT or 0))
  local level = in_group and TOOL_GROUP_DEPTH or 1
  local text = pad .. '⛔ ' .. require('cc.config').options.permission_denials.label
    .. ': ' .. tool_name
  if summary ~= '' then
    text = text .. ' — ' .. summary:gsub('\n', ' ')
  end
  local lines, levels = { text }, { level }
  if type(reason) == 'string' and reason ~= '' then
    for _, l in ipairs(vim.split(reason, '\n', { plain = true })) do
      lines[#lines + 1] = pad .. '  ' .. l
      levels[#levels + 1] = level
    end
  end
  local lnum = self:_append(lines, levels, false)
  if not in_group then self:_mark_trail(lnum) end
end

---@param behavior 'allow'|'deny'|'remote'
---@param tool_name string
---@param kind 'permission'|'denial'|nil
function Output:render_permission_outcome(behavior, tool_name, kind)
  self:flush_pending_delta()
  local icon = behavior == 'allow' and '✓' or '✗'
  local verb = behavior == 'allow' and 'Allowed' or 'Denied'
  if behavior == 'remote' then
    icon = '⇄'
    verb = 'Answered remotely'
  elseif behavior == 'deferred' then
    icon = '⏸'
    verb = 'Deferred (queued for you)'
  end
  local bufnr = self:ensure_buffer()
  local prefix = '⚠ Permission: ' .. tool_name
  if kind == 'denial' then
    verb = behavior == 'allow' and 'Approved' or 'Dismissed'
    prefix = '⛔ ' .. require('cc.config').options.permission_denials.label .. ': ' .. tool_name
  end
  self:_with_tail_anchor(function()
    local line_count = vim.api.nvim_buf_line_count(bufnr)
    -- The prompt line is normally the tail, but the tool body and notices
    -- (e.g. Remote Control disabled while the prompt was open) can land
    -- after it. Replace the prompt line itself, wherever it is. Its indent
    -- depends on whether it sits in a tool group, so keep it.
    local lnum, indent = line_count, string.rep(' ', TOOL_INDENT)
    local found = false
    for i = line_count, 1, -1 do
      local line = vim.api.nvim_buf_get_lines(bufnr, i - 1, i, false)[1] or ''
      local lead, rest = line:match('^(%s*)(.*)$')
      if rest == prefix or rest:sub(1, #prefix + 1) == prefix .. ' ' then
        lnum, indent, found = i, lead, true
        break
      end
    end
    -- A denial header is followed by its reason, so the tail fallback
    -- would overwrite the wrong line.
    if kind == 'denial' and not found then return end
    self:_set_line(lnum, indent .. icon .. ' ' .. verb .. ': ' .. tool_name)
  end)
end

--- Render a transcript record (from history.read_transcript) without the
--- streaming state machine. Used on resume to replay prior conversation.
---@param rec table one of { type='user_text'|'synthetic_notice'|'user_tool_result'|'assistant', ... }
function Output:render_historical_record(rec)
  if rec.type == 'user_text' then
    self:render_user_turn(rec.text or '')
  elseif rec.type == 'synthetic_notice' then
    self:render_notice(rec.text or '')
  elseif rec.type == 'user_tool_result' then
    if rec.tool_use_id then
      self:render_tool_result(rec.tool_use_id, rec.content, rec.is_error)
    end
  elseif rec.type == 'assistant' then
    self:begin_assistant_turn()
    local config = require('cc.config').options
    local highlight_agent = config.markdown_highlight and config.markdown_highlight.agent
    for _, block in ipairs(rec.blocks or {}) do
      if type(block) == 'table' then
        if block.type == 'text' then
          -- Append text paragraph at fold level 1.
          local start_lnum = self:_append({ '  ' }, { 1 }, false)
          self:_mark_trail(start_lnum)
          self:_note_message_text(start_lnum)
          self:_append_to_last_line(block.text or '')
          if highlight_agent then
            local end_lnum = vim.api.nvim_buf_line_count(self.bufnr)
            require('cc.md_highlight').add_range(self.bufnr, start_lnum, end_lnum)
          end
        elseif block.type == 'thinking' then
          if config.show_thinking then
            local start_lnum = self:_append({ '  ∴ Thinking... ' }, { 1 }, false)
            self:_mark_trail(start_lnum)
            self:_append_to_last_line(block.thinking or '')
            self:_note_empty_thinking(start_lnum)
            if highlight_agent then
              local end_lnum = vim.api.nvim_buf_line_count(self.bufnr)
              require('cc.md_highlight').add_range(self.bufnr, start_lnum, end_lnum)
            end
          end
        elseif block.type == 'tool_use' then
          self:on_content_block_start(block)
          self:on_content_block_stop(block, { historical = true })
        elseif Advisor.is_call(block) then
          local call = Advisor.as_tool_use(block)
          self:on_content_block_start(call)
          self:on_content_block_stop(call, { historical = true })
        elseif block.type == 'advisor_tool_result' then
          self:render_advisor_result(block.tool_use_id, block.content)
        end
      end
    end
    -- Stamp the turn so subsequent tool_results find their tool_use.
    self.streaming_block_type = nil
    self.streaming_tool_id = nil
    -- Anchor any later-arriving result/cost line to the end of this turn.
    self:end_assistant_turn()
  end
end

--- Render a dim one-line hook lifecycle event, inside the preceding tool's
--- fold when it follows a tool call, else at turn level.
---@param hook_name string
---@param phase string 'started' | 'response'
---@param elapsed_s number?
function Output:render_hook(hook_name, phase, elapsed_s)
  self:flush_pending_delta()
  local icon = '⚙'
  local suffix = ''
  if elapsed_s then
    suffix = string.format(' (%.1fs)', elapsed_s)
  end
  -- Right after a tool call the hook joins that tool's fold, level with its
  -- input. Anywhere else it is a plain turn-level line: a deeper level with
  -- no header above it would open an invisible fold.
  local turn = self.turn
  local last_id = turn and not turn.trail_start and turn.tool_ids[#turn.tool_ids]
  local last = last_id and M._buf_state[self.bufnr].tool_blocks[last_id]
  local level, indent = 1, TOOL_INDENT + 2
  if last then
    level, indent = last.depth or TOOL_DEPTH, (last.indent or TOOL_INDENT) + 2
  end
  local text = string.format('%s%s Hook: %s [%s]%s',
    string.rep(' ', indent), icon, hook_name, phase, suffix)
  local lnum = self:_append({ text }, { level }, false)
  if not last then self:_mark_trail(lnum) end
end

--- Render an agent plan snapshot (provider-neutral; e.g. codex
--- turn/plan/updated). Each step gets a todo-style status marker. Renders
--- as a foldable block at tool-group depth so repeated updates stay compact.
---@param steps table[] each { step: string, status: 'pending'|'inProgress'|'completed' }?
---@param explanation string?
function Output:render_plan(steps, explanation)
  self:flush_pending_delta()
  if (not steps or #steps == 0) and (not explanation or explanation == '') then
    return
  end
  -- A plan is turn-level content; a later tool call pulls it into the group.
  self:_mark_trail(self:_append({ '' }, { 1 }, false))
  local header_lnum = self:_append({ '  ▣ Plan:' }, { '>' .. TOOL_GROUP_DEPTH }, true)
  local lines = {}
  if explanation and explanation ~= '' then
    for _, l in ipairs(vim.split(explanation, '\n', { plain = true })) do
      table.insert(lines, '    ' .. l)
    end
  end
  for _, s in ipairs(steps or {}) do
    local marker = '□'
    if s.status == 'completed' then
      marker = '✓'
    elseif s.status == 'inProgress' or s.status == 'in_progress' then
      marker = '◐'
    end
    table.insert(lines, '    ' .. marker .. ' ' .. tostring(s.step or s.title or ''))
  end
  local levels = {}
  for i = 1, #lines do levels[i] = 2 end
  self:_append(lines, levels, false)
  return header_lnum
end

--- Set window-local foldlevel for the output window.
---@param level integer
function Output:set_fold_level(level)
  if self.winid and vim.api.nvim_win_is_valid(self.winid) then
    vim.wo[self.winid].foldlevel = level
    M.schedule_refresh_carets(self.bufnr)
  end
end

--- Start a one-time history replay. Markdown ranges registered until
--- finalize_history_replay are parsed once at the end instead of per block.
function Output:begin_history_replay()
  local bufnr = self.bufnr
  if not (bufnr and bufnr > 0 and vim.api.nvim_buf_is_valid(bufnr)) then return end
  local hl = require('cc.config').options.markdown_highlight
  if hl and (hl.agent or hl.user) then
    require('cc.md_highlight').begin_batch(bufnr)
  end
end

--- Finish a one-time history replay while the prompt window may still have
--- focus. Re-apply foldlevel now so newly-created expression folds begin in
--- their configured default state, then redraw all windows before a later
--- WinEnter can make that state change appear focus-driven.
function Output:finalize_history_replay()
  local bufnr = self.bufnr
  if not (bufnr and bufnr > 0 and vim.api.nvim_buf_is_valid(bufnr)) then return end
  require('cc.md_highlight').end_batch(bufnr)
  M._flush_pending_fold_closes(bufnr)
  self:commit_last_message()
  for _, winid in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(winid) == bufnr then
      self:_ensure_fold_opts(winid)
      -- zX reapplies the window's existing foldlevel without the `zv` cursor
      -- opening performed by zx. win_execute does not transfer user focus.
      pcall(vim.fn.win_execute, winid, 'silent! normal! zX')
    end
  end
  -- Closing historical result folds shrinks the display above the cursor.
  -- The cursor can still be on the last buffer line while that line rises
  -- several screen rows off the window bottom, so re-run the established
  -- tail anchor after all fold manipulation is complete.
  self:_follow_tail()
  M.refresh_carets(bufnr)
  pcall(vim.cmd, 'redraw!')
end

M.Output = Output
do
  local tool_body = require('cc.output.tool_body')
  M.summarize_tool_input = tool_body.summarize_tool_input
  M._extract_yaml_scalar = tool_body.extract_yaml_scalar
  M._extract_yaml_scalar_at = tool_body.extract_yaml_scalar_at
  M._full_body_fragment = tool_body.full_body_fragment
  M._default_tool_body = tool_body.default_tool_body
  M._extract_browser_batch_js_fragments = tool_body.extract_browser_batch_js_fragments
  local timers = require('cc.output.timers')
  Output.start_tool_timer = timers.start
  Output.stop_tool_timer = timers.stop
  Output.stop_all_tool_timers = timers.stop_all
  Output.update_tool_elapsed = timers.update_elapsed
end
return M
