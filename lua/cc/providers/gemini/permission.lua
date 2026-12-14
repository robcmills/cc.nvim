-- ACP `session/request_permission` → cc.nvim's permission prompt.
-- Installed as methods on the Gemini provider.
--
-- The answer is an optionId taken from the request's own options, chosen by
-- kind (allow_once, allow_always, reject_once, reject_always), never a
-- hard-coded Gemini enum. Requests still open when a turn is cancelled are
-- answered `cancelled`, as ACP requires.

local Tools = require('cc.providers.gemini.tools')

local M = {}

--- The option to answer with for a prompt choice.
---@param options table[]
---@param behavior 'allow'|'deny'
---@param variant string?
---@return string? option_id
function M.pick_option(options, behavior, variant)
  local wanted
  if behavior == 'allow' then
    wanted = variant == 'allow_always' and { 'allow_always', 'allow_once' } or { 'allow_once', 'allow_always' }
  else
    wanted = { 'reject_once', 'reject_always' }
  end
  for _, kind in ipairs(wanted) do
    for _, opt in ipairs(options or {}) do
      if opt.kind == kind then return opt.optionId end
    end
  end
  return nil
end

---@param id any JSON-RPC request id
---@param option_id string?
function M:_answer_permission(id, option_id)
  if not self.open_permissions[id] then return end
  self.open_permissions[id] = nil
  local outcome = option_id and { outcome = 'selected', optionId = option_id } or { outcome = 'cancelled' }
  self.transport:respond(id, { outcome = outcome })
  if self.instance then
    self.instance.awaiting_input = next(self.open_permissions) ~= nil
    self:_refresh()
  end
end

---@param id any
---@param params table
function M:_request_permission(id, params)
  local call = params.toolCall or {}
  local name, input = Tools.for_call(call)
  self.open_permissions[id] = true
  if self.instance then self.instance.awaiting_input = true end
  if self.output then self.output:render_permission_request(name, input) end
  require('cc.permission_prompt').request(name, input, function(behavior, variant, _, source)
    if self.output then self.output:render_permission_outcome(behavior, name) end
    if source == 'closed' then
      self:_answer_permission(id, nil)
      return
    end
    self:_answer_permission(id, M.pick_option(params.options, behavior, variant))
  end, { provider = 'gemini', instance = self.instance, request_id = id })
end

--- Answer every open request `cancelled` (turn interrupted).
function M:_cancel_permissions()
  for id in pairs(self.open_permissions) do self:_answer_permission(id, nil) end
  if self.instance then require('cc.permission_prompt').close_pending(self.instance) end
end

return M
