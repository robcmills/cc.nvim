-- Gemini provider: drives an Agent Client Protocol agent (JSON-RPC over
-- stdio) behind the provider interface. The default is `agy acp`
-- (Antigravity CLI, Google sign-in); `gemini --acp` behind a launcher
-- (`op-agent GEMINI_API_KEY -- gemini --acp`) works as a fallback.
--
-- Wire methods (Gemini CLI 0.73 AGENT_METHODS): initialize, session/new,
-- session/load, session/prompt, session/cancel (notification),
-- session/set_mode, session/set_model. Server → client: session/update
-- (see gemini/updates.lua) and session/request_permission
-- (gemini/permission.lua). No fs/terminal capability is advertised, so the
-- agent uses the local disk and its own shell.

local Config = require('cc.config')
local Transport = require('cc.providers.acp.transport')

local M = {}

M.name = 'gemini'

---@type cc.ProviderCapabilities
M.capabilities = {
  permission_modes = true,
  effort = true,
  cost_usd = false,
  slash_commands = false,
  auto_rename = false,
  local_history = true,
  plan_mode = false,
  remote_control = false,
}

--- True when the command runs Gemini CLI (its transcripts are readable
--- jsonl); agy keeps conversations in SQLite that cc.nvim does not read.
---@param opts { cmd: string, args: string[] }
---@return boolean
function M.is_gemini_cli(opts)
  for _, word in ipairs(vim.list_extend({ opts.cmd }, opts.args)) do
    if vim.fs.basename(word) == 'gemini' then return true end
  end
  return false
end

---@return { cmd: string, args: string[], env: table<string,string>, model: string?, approval_mode: string }
function M.options()
  local p = (Config.options.providers or {}).gemini or {}
  return {
    cmd = p.cmd or 'agy',
    args = p.args or { 'acp' },
    env = p.env or {},
    model = p.model,
    approval_mode = p.approval_mode or 'default',
  }
end

---@class cc.GeminiProvider
local Gemini = {}
Gemini.__index = Gemini
for _, mod in ipairs({ 'updates', 'permission' }) do
  for k, fn in pairs(require('cc.providers.gemini.' .. mod)) do
    if type(fn) == 'function' and k:sub(1, 1) == '_' then Gemini[k] = fn end
  end
end
for k, fn in pairs(require('cc.providers.gemini.session')) do Gemini[k] = fn end

---@param ctx cc.ProviderCtx
---@return cc.GeminiProvider
function M.attach(ctx)
  local opts = M.options()
  if ctx.model ~= nil then opts.model = ctx.model end
  if ctx.effort ~= nil and opts.model then
    opts.model = require('cc.providers.gemini.effort').slug(opts.model, ctx.effort) or opts.model
  end
  opts.cwd = ctx.cwd or vim.fn.getcwd()
  local self = setmetatable({
    name = M.name,
    capabilities = M.capabilities,
    opts = opts,
    instance = ctx.instance,
    session = ctx.session,
    output = ctx.output,
    resume_id = ctx.resume_id,
    -- A cc.nvim or ACP mode name, resolved once the session lists its modes.
    start_mode = ctx.permission_mode or opts.approval_mode or 'default',
    on_session_id = ctx.on_session_id,
    on_exit = ctx.on_exit,
    tools = {},
    open_permissions = {},
    queued = {},
    _prose_text = '',
  }, Gemini)
  self.transport = Transport.new({
    label = 'gemini',
    on_message = function(msg) self:_on_message(msg) end,
    on_exit = function(code, signal) if self.on_exit then self.on_exit(code, signal) end end,
  })
  return self
end

function Gemini:spawn()
  local args = vim.list_extend({}, self.opts.args)
  self.transport:spawn(self.opts.cmd, args, self.opts.cwd, self.opts.env)
  -- The launcher's pid: an ancestor of every tool the agent runs, which is
  -- how jarvis identifies a Gemini caller (agents inventory `pid`).
  self.pid = self.transport.pid
  self:_start_protocol()
end

function Gemini:is_alive() return self.transport:is_alive() end
function Gemini:close() self.transport:close() end
function Gemini:start_dump(path) self.transport:start_dump(path) end
function Gemini:stop_dump() self.transport:stop_dump() end

function Gemini:_refresh()
  if not self.instance then return end
  pcall(function()
    require('cc.statusline_spinner').sync(self.instance)
    require('cc.statusline').refresh(self.instance)
  end)
end

---@param prefix string
---@param err table?
function Gemini:_notify_error(prefix, err)
  local detail = err and (err.message or vim.inspect(err)) or 'unknown error'
  vim.notify('cc.nvim [gemini]: ' .. prefix .. ': ' .. detail, vim.log.levels.ERROR)
  if self.output then self.output:render_notice('gemini: ' .. prefix .. ': ' .. detail) end
end

---@param msg table server request or notification
function Gemini:_on_message(msg)
  if msg.method == 'session/update' then
    self:_on_session_update(msg.params or {})
  elseif msg.method == 'session/request_permission' and msg.id ~= nil then
    if self.session then self.session:touch() end
    self:_request_permission(msg.id, msg.params or {})
  elseif msg.id ~= nil then
    self.transport:respond_error(msg.id, -32601, 'cc.nvim does not support ' .. tostring(msg.method))
  end
end

--- History straight from local transcripts; always answers.
---@param opts { all: boolean?, cwd: string? }?
---@param cb fun(entries: cc.HistoryEntry[])
function M.list_history(opts, cb)
  opts = opts or {}
  local ok, entries = pcall(function()
    if not M.is_gemini_cli(M.options()) then return {} end
    local History = require('cc.providers.gemini.history')
    return History.list(History.gemini_dir(M.options().env.GEMINI_CLI_HOME))
  end)
  if not ok then entries = {} end
  local cwd = vim.fn.resolve(opts.cwd or vim.fn.getcwd())
  cb(vim.tbl_filter(function(e) return opts.all or (e.cwd and vim.fn.resolve(e.cwd) == cwd) end, entries))
end

function M.format_history_entry(entry, show_cwd)
  return require('cc.history').format_entry(entry, show_cwd)
end

--- History replays from session/load once the agent connects.
function M.prerender_resume(inst, session_id)
  inst.output:render_notice('resuming ' .. tostring(session_id):sub(1, 8) .. '…')
end

M.Gemini = Gemini
return M
