-- User-facing :Cc* commands.

local M = {}

--- Split the position-independent `remote[=name]` keyword from the rest.
---@param fargs string[]
---@return string[] positional
---@return boolean|string? remote
local function split_remote(fargs)
  local positional, remote = {}, nil
  for _, arg in ipairs(fargs) do
    local name = arg:match('^remote=(.*)$')
    if arg == 'remote' or name ~= nil then
      remote = name and name ~= '' and name or true
    else
      table.insert(positional, arg)
    end
  end
  return positional, remote
end

--- Parse position-independent Remote Control keywords and positional model/effort.
---@param fargs string[]
---@return { model: string?, effort: string?, remote: boolean|string? }? opts
---@return string? err
function M.parse_new_args(fargs)
  local positional, remote = split_remote(fargs)
  if #positional > 2 then
    return nil, 'cc.nvim: :CcNew [model] [effort] [remote[=name]]'
  end
  local model, effort = positional[1], positional[2]
  if effort and not require('cc.effort').is_valid(effort) then
    return nil, 'cc.nvim: invalid effort "' .. effort .. '". Use one of: '
      .. table.concat(require('cc.effort').levels(), ', ')
  end
  return { model = model, effort = effort, remote = remote }
end

--- Parse :CcResume arguments: an optional session id or provider filter plus
--- the position-independent `remote[=name]` keyword.
---@param fargs string[]
---@return { target: string?, remote: boolean|string? }? opts
---@return string? err
function M.parse_resume_args(fargs)
  local positional, remote = split_remote(fargs)
  if #positional > 1 then
    return nil, 'cc.nvim: :CcResume [id|claude|codex|gemini] [remote[=name]]'
  end
  return { target = positional[1], remote = remote }
end

function M.create()
  local cc = require('cc')

  vim.api.nvim_create_user_command('CcNew', function(opts)
    local parsed, err = M.parse_new_args(opts.fargs)
    if not parsed then
      vim.notify(err, vim.log.levels.WARN)
      return
    end
    cc.open(parsed)
  end, {
    nargs = '*',
    complete = function(arg_lead, cmd_line, cursor_pos)
      local before = cmd_line:sub(1, cursor_pos)
      local args = before:match('^%s*CcNew%s+(.*)$') or ''
      local positional, has_remote = 0, false
      for arg in args:gmatch('(%S+)%s+') do
        if arg == 'remote' or arg:match('^remote=') then
          has_remote = true
        else
          positional = positional + 1
        end
      end
      local out = {}
      if positional == 0 then
        out = require('cc.model').complete(arg_lead)
      elseif positional == 1 then
        for _, level in ipairs(require('cc.effort').levels()) do
          if level:sub(1, #arg_lead) == arg_lead then table.insert(out, level) end
        end
      end
      if positional <= 2 and not has_remote
          and ('remote'):sub(1, #arg_lead) == arg_lead then
        table.insert(out, 'remote')
      end
      return out
    end,
    desc = 'Open cc.nvim with optional model, reasoning effort, and Remote Control',
  })

  vim.api.nvim_create_user_command('CcClose', function() cc.close() end,
    { desc = 'Close cc.nvim' })

  vim.api.nvim_create_user_command('CcToggle', function() cc.toggle() end,
    { desc = 'Toggle cc.nvim' })

  vim.api.nvim_create_user_command('CcClear', function() cc.new_session() end,
    { desc = 'Start a fresh cc.nvim session in the current windows' })

  vim.api.nvim_create_user_command('CcSend', function() cc.submit() end,
    { desc = 'Submit prompt to Claude' })

  vim.api.nvim_create_user_command('CcStop', function() cc.stop() end,
    { desc = 'Interrupt current Claude generation' })

  vim.api.nvim_create_user_command('CcFold', function(opts)
    local level = tonumber(opts.args)
    if not level then
      vim.notify('cc.nvim: :CcFold N (0..4)', vim.log.levels.WARN)
      return
    end
    cc.set_fold_level(level)
  end, { nargs = 1, desc = 'Set cc.nvim output fold level (0..4)' })

  vim.api.nvim_create_user_command('CcPlan', function() cc.plan() end,
    { desc = 'Open cc.nvim in plan mode' })

  vim.api.nvim_create_user_command('CcPlanShow', function() cc.plan_show() end,
    { desc = 'Show the most recent plan file (or pick from ~/.claude/plans)' })

  vim.api.nvim_create_user_command('CcResume', function(opts)
    local parsed, err = M.parse_resume_args(opts.fargs)
    if not parsed then
      vim.notify(err, vim.log.levels.WARN)
      return
    end
    local resume_opts = { remote = parsed.remote }
    if parsed.target == 'claude' or parsed.target == 'codex' or parsed.target == 'gemini' then
      cc.history(false, parsed.target, resume_opts)
    elseif parsed.target then
      cc.resume(parsed.target, nil, resume_opts)
    else
      cc.history(false, nil, resume_opts)
    end
  end, {
    nargs = '*',
    complete = function(arg_lead, cmd_line, cursor_pos)
      local before = cmd_line:sub(1, cursor_pos)
      local args = before:match('^%s*CcResume%s+(.*)$') or ''
      local positional, has_remote = 0, false
      for arg in args:gmatch('(%S+)%s+') do
        if arg == 'remote' or arg:match('^remote=') then
          has_remote = true
        else
          positional = positional + 1
        end
      end
      local out = {}
      if positional == 0 then
        for _, provider in ipairs({ 'claude', 'codex', 'gemini' }) do
          if provider:sub(1, #arg_lead) == arg_lead then table.insert(out, provider) end
        end
      end
      if not has_remote and ('remote'):sub(1, #arg_lead) == arg_lead then
        table.insert(out, 'remote')
      end
      return out
    end,
    desc = 'Resume a cc.nvim session (optional id or provider filter, and remote[=name])',
  })

  vim.api.nvim_create_user_command('CcContinue', function() cc.continue_last() end,
    { desc = 'Resume most recent cc.nvim session for current cwd' })

  vim.api.nvim_create_user_command('CcHistory', function(opts)
    cc.history(opts.bang)
  end, { bang = true, desc = 'Pick a session to resume (! for all projects)' })

  vim.api.nvim_create_user_command('CcRename', function(opts)
    cc.rename(opts.args)
  end, { nargs = '?', desc = 'Rename current cc.nvim session (no arg shows current)' })

  vim.api.nvim_create_user_command('CcEffort', function(opts)
    cc.effort(opts.args)
  end, {
    nargs = '?',
    complete = function(arg_lead)
      local out = {}
      for _, l in ipairs(require('cc.effort').levels()) do
        if l:sub(1, #arg_lead) == arg_lead then
          table.insert(out, l)
        end
      end
      return out
    end,
    desc = 'Set reasoning effort level (low|medium|high|xhigh|max|auto)',
  })

  vim.api.nvim_create_user_command('CcModel', function(opts)
    cc.model(opts.args)
  end, {
    nargs = '?',
    complete = function(arg_lead)
      local inst = cc._get_instance()
      local provider = inst and inst.provider and inst.provider.name
      return require('cc.model').complete(arg_lead, provider)
    end,
    desc = 'Set the model for subsequent conversation turns',
  })

  vim.api.nvim_create_user_command('CcModelsUpdate', function(opts)
    local provider = opts.args ~= '' and opts.args or nil
    if provider and provider ~= 'claude' and provider ~= 'codex' and provider ~= 'gemini' then
      vim.notify('cc.nvim: :CcModelsUpdate [claude|codex|gemini]', vim.log.levels.WARN)
      return
    end
    require('cc.models').update(provider and { providers = { provider } } or nil)
  end, {
    nargs = '?',
    complete = function(arg_lead)
      local out = {}
      for _, provider in ipairs({ 'claude', 'codex', 'gemini' }) do
        if provider:sub(1, #arg_lead) == arg_lead then table.insert(out, provider) end
      end
      return out
    end,
    desc = 'Fetch the available models from the provider CLIs and refresh model completion',
  })

  vim.api.nvim_create_user_command('CcPermissionMode', function(opts)
    cc.set_permission_mode(opts.args)
  end, {
    nargs = '?',
    complete = function(arg_lead)
      local out = {}
      for _, m in ipairs(cc.PERMISSION_MODES) do
        if m:sub(1, #arg_lead) == arg_lead then
          table.insert(out, m)
        end
      end
      return out
    end,
    desc = 'Set permission mode (acceptEdits|auto|bypassPermissions|default|dontAsk|plan); no arg opens a picker with one-line descriptions',
  })

  vim.api.nvim_create_user_command('CcRemote', function(opts)
    cc.remote_control(opts.args)
  end, { nargs = '?', desc = 'Toggle Claude Remote Control (optional title shown in claude.ai)' })

  vim.api.nvim_create_user_command('CcPromptAutosize', function(opts)
    local arg = (opts.args or ''):lower()
    if arg ~= '' and arg ~= 'on' and arg ~= 'off' then
      vim.notify('cc.nvim: :CcPromptAutosize [on|off]', vim.log.levels.WARN)
      return
    end
    cc.prompt_autosize(arg == '' and nil or arg)
  end, {
    nargs = '?',
    complete = function() return { 'on', 'off' } end,
    desc = 'Toggle prompt window autosize (on|off)',
  })

  vim.api.nvim_create_user_command('CcLoadFixture', function(opts)
    cc.load_fixture(opts.args)
  end, {
    nargs = 1,
    complete = function(arg_lead)
      local seen, out = {}, {}
      local function add(name)
        if not seen[name] then
          seen[name] = true
          if name:sub(1, #arg_lead) == arg_lead then table.insert(out, name) end
        end
      end
      for _, dir in ipairs({ 'tests/fixtures/jsonl', 'tests/fixtures/ndjson' }) do
        for _, path in ipairs(vim.api.nvim_get_runtime_file(dir, true)) do
          for _, file in ipairs(vim.fn.glob(path .. '/*', false, true)) do
            local base = vim.fn.fnamemodify(file, ':t:r')
            if base ~= 'README' then add(base) end
          end
        end
      end
      table.sort(out)
      return out
    end,
    desc = 'Load a test fixture into a fresh cc.nvim session (read-only)',
  })

  vim.api.nvim_create_user_command('CcStatus', function()
    require('cc.status').open()
  end, { desc = 'Show current cc.nvim session status in a floating window' })

  vim.api.nvim_create_user_command('CcMarkUnread', function()
    if not require('cc').mark_unread(vim.api.nvim_get_current_buf()) then
      vim.notify('cc.nvim: not a cc.nvim buffer', vim.log.levels.WARN)
    end
  end, { desc = 'Mark the current cc.nvim session unread until next viewed' })

  vim.api.nvim_create_user_command('CcJumpToLastMessage', function()
    if require('cc').jump_to_last_message(vim.api.nvim_get_current_buf()) == nil then
      vim.notify('cc.nvim: not a cc.nvim buffer', vim.log.levels.WARN)
    end
  end, { desc = "Jump to the start of the latest turn's last agent message" })

  local function step_message(fn, none)
    local jumped = require('cc')[fn](vim.api.nvim_get_current_buf())
    if jumped == nil then
      vim.notify('cc.nvim: not a cc.nvim buffer', vim.log.levels.WARN)
    elseif not jumped then
      vim.notify('cc.nvim: ' .. none, vim.log.levels.INFO)
    end
  end

  vim.api.nvim_create_user_command('CcJumpToNextMessage', function()
    step_message('jump_to_next_message', 'no newer reply')
  end, { desc = "Jump to the next turn's last agent message below the cursor" })

  vim.api.nvim_create_user_command('CcJumpToPrevMessage', function()
    step_message('jump_to_prev_message', 'no older reply')
  end, { desc = "Jump to the previous turn's last agent message above the cursor" })

  vim.api.nvim_create_user_command('CcPeek', function()
    require('cc.peek').peek_command()
  end, { desc = 'Tail a running Bash tool call in a floating window' })

  vim.api.nvim_create_user_command('CcPeekInstall', function()
    require('cc.peek').install()
  end, { desc = 'Install the cc-peek PreToolUse hook in ~/.claude/settings.json' })

  vim.api.nvim_create_user_command('CcPeekUninstall', function()
    require('cc.peek').uninstall()
  end, { desc = 'Remove the cc-peek PreToolUse hook from ~/.claude/settings.json' })

  vim.api.nvim_create_user_command('CcDumpNdjson', function(opts)
    local inst = cc._get_instance()
    if not inst or not inst.process then
      vim.notify('cc.nvim: no active process to dump', vim.log.levels.WARN)
      return
    end
    if opts.args and opts.args ~= '' then
      inst.process:start_dump(vim.fn.expand(opts.args))
    else
      inst.process:stop_dump()
    end
  end, { nargs = '?', desc = 'Tee raw NDJSON to file (no arg = stop)' })
end

return M
