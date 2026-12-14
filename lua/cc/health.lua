-- :checkhealth cc

local M = {}
local Command = require('cc.command')

local function version_ge(v, min)
  local va, vb = v:match('(%d+)%.(%d+)')
  local ma, mb = min:match('(%d+)%.(%d+)')
  va, vb, ma, mb = tonumber(va), tonumber(vb), tonumber(ma), tonumber(mb)
  if not (va and vb and ma and mb) then return false end
  if va ~= ma then return va > ma end
  return vb >= mb
end

local function check_claude(h)
  local opts = require('cc.providers.claude').options()
  local cmd = opts.cmd
  if opts.effort and not require('cc.effort').is_valid(opts.effort) then
    h.error('providers.claude.effort "' .. tostring(opts.effort)
      .. '" invalid (expected low | medium | high | xhigh | max | auto)')
  end
  -- version check
  local version_out = vim.fn.system(Command.argv(cmd, { '--version' }))
  if vim.v.shell_error ~= 0 then
    h.error('configured Claude command `' .. cmd .. '` failed:\n'
      .. version_out:sub(1, 200))
    return
  end
  h.ok('claude command: ' .. cmd)
  local version = version_out:match('(%d+%.%d+%.%d+)')
  if version then
    if version_ge(version, '2.1') then
      h.ok('claude version: ' .. version .. ' (stream-json supported)')
    else
      h.warn('claude version: ' .. version .. ' (may not support --include-partial-messages)')
    end
  else
    h.warn('could not parse claude --version output: ' .. version_out:sub(1, 60))
  end

  -- Optional: auth status (best-effort — claude's output format isn't stable)
  h.info('Checking claude auth status...')
  local auth = vim.fn.system(Command.argv(cmd, { 'auth', 'status' }))
  if vim.v.shell_error == 0 then
    h.ok('claude auth: ok')
  else
    h.warn('claude auth check failed:\n' .. auth:sub(1, 200))
  end
end

local function check_gemini(h)
  local opts = require('cc.providers.gemini').options()
  local exe = vim.fn.exepath(opts.cmd)
  if exe == '' then
    h.error('gemini command not found: ' .. opts.cmd)
    return
  end
  h.ok('gemini command: ' .. exe .. ' ' .. table.concat(opts.args, ' '))
  if opts.cmd == 'gemini' or opts.cmd == 'agy' then
    local out = vim.fn.system({ opts.cmd, '--version' })
    h.info(opts.cmd .. ' version: ' .. vim.trim(out))
  end
  if not require('cc.providers.gemini.modes').to_acp(opts.approval_mode) then
    h.error('providers.gemini.approval_mode "' .. tostring(opts.approval_mode) .. '" is not a known mode')
  end
  h.info('auth: the agent\'s own (agy: Google sign-in via `agy acp --login`; gemini: GEMINI_CLI_HOME settings / env); cc.nvim does not log in')
end

local function check_codex(h)
  local codex = require('cc.providers.codex')
  local opts = codex.options()
  if opts.effort and not require('cc.effort').is_valid(opts.effort) then
    h.error('providers.codex.effort "' .. tostring(opts.effort)
      .. '" invalid (expected low | medium | high | xhigh | max | auto)')
  end
  local exe = vim.fn.exepath(opts.cmd)
  if exe == '' then
    h.error('`' .. opts.cmd .. '` not found in PATH')
    return
  end
  h.ok('codex binary: ' .. exe)

  local version_out = vim.fn.system({ opts.cmd, '--version' })
  local version = version_out:match('(%d+%.%d+%.%d+)')
  if version then
    h.ok('codex version: ' .. version)
  else
    h.warn('could not parse codex --version output: ' .. version_out:sub(1, 60))
  end

  -- app-server subcommand availability (cc.nvim's codex transport).
  vim.fn.system({ opts.cmd, 'app-server', '--help' })
  if vim.v.shell_error == 0 then
    h.ok('codex app-server: available')
  else
    h.error('`' .. opts.cmd .. ' app-server` not available — upgrade codex '
      .. '(cc.nvim was verified against codex-cli 0.144.x)')
  end

  -- Validate provider-specific option values.
  local POLICIES = { untrusted = true, ['on-request'] = true, never = true }
  if opts.approval_policy and not POLICIES[opts.approval_policy] then
    h.error('providers.codex.approval_policy "' .. tostring(opts.approval_policy)
      .. '" invalid (expected untrusted | on-request | never)')
  end
  local SANDBOXES = { ['read-only'] = true, ['workspace-write'] = true, ['danger-full-access'] = true }
  if opts.sandbox and not SANDBOXES[opts.sandbox] then
    h.error('providers.codex.sandbox "' .. tostring(opts.sandbox)
      .. '" invalid (expected read-only | workspace-write | danger-full-access)')
  end

  h.info('Checking codex auth status...')
  local auth = vim.fn.system({ opts.cmd, 'login', 'status' })
  if vim.v.shell_error == 0 then
    h.ok('codex auth: ' .. (auth:gsub('%s+$', '')))
  else
    h.warn('codex auth check failed:\n' .. auth:sub(1, 200))
  end
end

function M.check()
  local h = vim.health or require('health')
  h.start('cc.nvim')

  -- Neovim version
  local nvim_version = vim.fn.has('nvim-0.10') == 1 and '0.10+' or 'older'
  if vim.fn.has('nvim-0.10') == 1 then
    h.ok('Neovim ' .. nvim_version .. ' (inline virt_text supported)')
  else
    h.error('Neovim 0.10+ required for inline virt_text carets')
  end

  -- libuv availability
  if vim.uv or vim.loop then
    h.ok('libuv: available (spawn + pipes work)')
  else
    h.error('libuv not available')
  end

  -- Provider selection + provider-specific checks.
  local Providers = require('cc.providers')
  local provider_name = Providers.current_name()
  local P, perr = Providers.current()
  if not P then
    h.error(tostring(perr))
    return
  end
  h.ok('provider: ' .. provider_name)
  if provider_name == 'codex' then
    check_codex(h)
  elseif provider_name == 'gemini' then
    check_gemini(h)
  else
    check_claude(h)
  end

  -- ---------------------------------------------------------------------------
  -- cc-peek
  -- ---------------------------------------------------------------------------
  h.start('cc-peek')

  local script_path = vim.fn.expand('~/.claude/hooks/cc-peek-wrap.sh')
  local settings_path = vim.fn.expand('~/.claude/settings.json')
  local cache_root = require('cc.peek')._cache_root

  -- 1. Hook script exists and is executable.
  if vim.fn.filereadable(script_path) ~= 1 then
    h.warn('hook script missing at ' .. script_path .. ' — run :CcPeekInstall')
  elseif vim.fn.executable(script_path) ~= 1 then
    h.warn('hook script not executable: ' .. script_path .. ' — run :CcPeekInstall')
  else
    h.ok('hook script: ' .. script_path)
  end

  -- 2. settings.json registers the hook under PreToolUse / Bash.
  local registered = false
  if vim.fn.filereadable(settings_path) == 1 then
    local raw = table.concat(vim.fn.readfile(settings_path), '\n')
    local ok_decode, decoded = pcall(vim.json.decode, raw,
      { luanil = { object = true, array = true } })
    if ok_decode and type(decoded) == 'table'
        and type(decoded.hooks) == 'table'
        and type(decoded.hooks.PreToolUse) == 'table' then
      for _, group in ipairs(decoded.hooks.PreToolUse) do
        if type(group) == 'table' and group.matcher == 'Bash' and type(group.hooks) == 'table' then
          for _, hook in ipairs(group.hooks) do
            if type(hook) == 'table' and hook.command
                and tostring(hook.command):find('cc%-peek%-wrap%.sh') then
              registered = true
              break
            end
          end
        end
        if registered then break end
      end
    end
  end
  if registered then
    h.ok('settings.json: PreToolUse hook registered for Bash')
  else
    h.warn('settings.json: cc-peek hook not registered — run :CcPeekInstall')
  end

  -- 3. Smoke test: invoke the script with a long-timeout Bash payload and
  -- check the output rewrites the command to tee into the cache root.
  if vim.fn.filereadable(script_path) == 1 and vim.fn.executable(script_path) == 1 then
    local payload = vim.json.encode({
      tool_name = 'Bash',
      session_id = 'health',
      tool_use_id = 'smoke',
      tool_input = { command = 'sleep 1', timeout = 60000 },
    })
    local out = vim.fn.system({ script_path }, payload)
    local needle = vim.pesc(cache_root)
    if vim.v.shell_error == 0 and out:find('tee ' .. needle) then
      h.ok('hook script smoke test passed (writes to ' .. cache_root .. ')')
    else
      h.error('hook script smoke test failed: ' .. out:sub(1, 200))
    end
    -- Clean up the dir the smoke test created.
    pcall(vim.fn.delete, cache_root .. '/health', 'rf')
  end

  -- 4. Cache dir permissions (informational — should be 0700 because the
  -- hook script applies umask 077 before mkdir).
  if vim.fn.isdirectory(cache_root) == 1 then
    local mode = vim.fn.getfperm(cache_root)
    if mode == 'rwx------' then
      h.ok('cache root: ' .. cache_root .. ' (perms ' .. mode .. ')')
    else
      h.warn('cache root: ' .. cache_root .. ' (perms ' .. mode .. ' — expected rwx------)')
    end
  else
    h.info('cache root: ' .. cache_root .. ' (not yet created)')
  end

  -- 5. Current-session log dir count (informational).
  local cc = require('cc')
  local inst = cc._get_instance and cc._get_instance() or nil
  local sid = inst and inst.session and inst.session.id or nil
  if sid then
    local dir = cache_root .. '/' .. sid
    if vim.fn.isdirectory(dir) == 1 then
      local files = vim.fn.glob(dir .. '/*.log', false, true)
      h.info(string.format('current session log dir: %s (%d log files)', dir, #files))
    else
      h.info('current session log dir: ' .. dir .. ' (none yet)')
    end
  end
end

return M
