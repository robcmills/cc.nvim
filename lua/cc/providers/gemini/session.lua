-- Gemini session lifecycle and turns over ACP: handshake, prompt, cancel,
-- model and approval-mode switches. Installed as methods on the provider.

local Modes = require('cc.providers.gemini.modes')

local M = {}

--- initialize → session/new | session/load. Split from spawn() so tests can
--- drive it over a stubbed transport.
function M:_start_protocol()
  self.transport:request('initialize', {
    protocolVersion = 1,
    -- An empty Lua table encodes as a JSON array; ACP wants an object.
    clientCapabilities = vim.empty_dict(),
    clientInfo = { name = 'cc.nvim', title = 'cc.nvim', version = require('cc').VERSION },
  }, function(_, err)
    if err then return self:_notify_error('initialize failed', err) end
    local params = { cwd = self.opts.cwd, mcpServers = {} }
    local method = 'session/new'
    if self.resume_id then
      method, params.sessionId = 'session/load', self.resume_id
      -- session/load streams the history as session/update before replying.
      self.session_id, self.replaying = self.resume_id, true
      if self.output then self.output:begin_history_replay() end
    end
    self.transport:request(method, params, function(result, serr)
      if serr then return self:_notify_error(method .. ' failed', serr) end
      self:_on_session_ready(result or {})
    end)
  end)
end

---@param result table session/new or session/load response
function M:_on_session_ready(result)
  self.session_id = result.sessionId or self.session_id
  if self.replaying and self.output then
    self:_close_prose()
    self.replaying = false
    self.output:render_notice('resumed ' .. tostring(self.session_id):sub(1, 8))
    self.output:finalize_history_replay()
  end
  local models, modes = result.models or {}, result.modes or {}
  self.available_modes = modes.availableModes
  self.available_models = models.availableModels
  self.mode_id = modes.currentModeId
  if self.session then
    self.session.id = self.session_id
    self.session.model = models.currentModelId or self.session.model
    self.session.permission_mode = Modes.to_cc(self.mode_id)
  end
  -- The model goes over ACP, not a CLI flag: agy acp has no -m.
  local want = self.opts.model
  if want and want ~= models.currentModelId then self:set_model(want) end
  local start = Modes.to_acp(self.start_mode, self.available_modes)
  if start and start ~= self.mode_id then self:set_permission_mode(start) end
  if self.on_session_id and self.session_id then self.on_session_id(self.session_id) end
  self:_refresh()
  local queued = self.queued
  self.queued = {}
  for _, text in ipairs(queued) do self:send(text) end
end

---@param text string
function M:send(text)
  if not self.session_id then
    table.insert(self.queued, text)
    return
  end
  self.prompting = true
  self.transport:request('session/prompt', {
    sessionId = self.session_id,
    prompt = { { type = 'text', text = text } },
  }, function(result, err) self:_on_prompt_done(result, err) end)
end

---@param result table? { stopReason, usage }
---@param err table?
function M:_on_prompt_done(result, err)
  self.prompting = false
  if not (self.output and self.session) then return end
  self:_close_prose()
  self.output:stop_all_tool_timers()
  self.tools = {}
  local turn = self.session:finish_turn()
  require('cc.seen').on_turn_finished(self.instance)
  local usage = (result or {}).usage
  if type(usage) == 'table' then
    turn.usage = {
      input_tokens = math.max(0, (usage.inputTokens or 0) - (usage.cachedReadTokens or 0)),
      output_tokens = usage.outputTokens or 0,
      cache_read_input_tokens = usage.cachedReadTokens or 0,
    }
  end
  local stop = (result or {}).stopReason
  if err then
    self.output:render_notice('Error: ' .. tostring(err.message or vim.inspect(err)))
  elseif stop == 'cancelled' then
    self.output:render_interrupted({ turn_ended_at = turn.turn_ended_at, turn_elapsed_ms = turn.turn_elapsed_ms })
  else
    if stop and stop ~= 'end_turn' then self.output:render_notice('gemini stopped: ' .. tostring(stop)) end
    self.output:render_result(turn)
  end
  self.output:on_turn_finished(self.instance)
  self:_refresh()
end

--- session/cancel is a notification; the open session/prompt then answers
--- with stopReason "cancelled". Truthy when sent.
---@return boolean?
function M:interrupt()
  if not (self:is_alive() and self.session_id and self.prompting) then return nil end
  self.transport:notify('session/cancel', { sessionId = self.session_id })
  self:_cancel_permissions()
  return true
end

---@param model string
---@param cb fun(ok: boolean, err: string?)?
function M:set_model(model, cb)
  self.opts.model = model
  if self.session then
    self.session.model = model
    self.session.context_window = nil
  end
  self:_refresh()
  if not self.session_id then
    if cb then cb(true) end
    return true
  end
  self.transport:request('session/set_model', { sessionId = self.session_id, modelId = model }, function(_, err)
    if err then self:_notify_error('set_model failed', err) end
    if cb then cb(err == nil, err and err.message or nil) end
  end)
  return true
end

--- Effort as the model-slug suffix (agy): a set_model to the sibling slug.
---@param effort string
---@param cb fun(ok: boolean, err: string?)?
---@return boolean
function M:set_effort(effort, cb)
  local current = self.session and self.session.model or self.opts.model
  local slug, err = require('cc.providers.gemini.effort').slug(current, effort, self.available_models)
  if not slug then
    if cb then cb(false, err) end
    return false
  end
  return self:set_model(slug, cb)
end

--- Switch the ACP session mode from a cc.nvim (Claude) mode name.
---@param mode string
---@return integer|boolean? request id when sent
function M:set_permission_mode(mode)
  if not self.session_id then return nil end
  local id = Modes.to_acp(mode, self.available_modes)
  if not id then
    vim.notify('cc.nvim [gemini]: no mode for ' .. tostring(mode) .. ' in this session', vim.log.levels.WARN)
    return nil
  end
  return self.transport:request('session/set_mode', { sessionId = self.session_id, modeId = id }, function(_, err)
    if err then return self:_notify_error('set_mode failed', err) end
    self.mode_id = id
    if self.session then self.session.permission_mode = Modes.to_cc(id) end
    self:_refresh()
  end)
end

return M
