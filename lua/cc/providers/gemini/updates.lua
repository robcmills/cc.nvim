-- ACP `session/update` notifications → session state and rendering.
-- Installed as methods on the Gemini provider (see providers/gemini.lua).
--
-- Gemini streams prose as agent_message_chunk / agent_thought_chunk with no
-- block ids, so one prose block stays open until the kind changes or a tool
-- starts. A tool that needs approval arrives twice as `tool_call` (pending,
-- then in_progress) before its `tool_call_update` result. On session/load
-- the same stream replays history, with user_message_chunk for prompts.

local Config = require('cc.config')
local Modes = require('cc.providers.gemini.modes')
local Tools = require('cc.providers.gemini.tools')

local M = {}

function M:_close_prose()
  if not self._open_prose then return end
  local kind = self._open_prose
  self._open_prose = nil
  self.output:on_content_block_stop({ type = kind })
  self.session.is_streaming = false
  if kind == 'text' and self._prose_text ~= '' then
    self.session:add_assistant_text(self._prose_text)
  end
  self._prose_text = ''
end

---@param kind 'text'|'thinking'
---@param text string
function M:_on_prose(kind, text)
  if type(text) ~= 'string' or text == '' then return end
  if kind == 'thinking' and not Config.options.show_thinking then return end
  if self._open_prose ~= kind then
    self:_close_prose()
    self.output:begin_assistant_turn()
    self.output:on_content_block_start({ type = kind })
    self.session.is_streaming = true
    self._open_prose = kind
  end
  self.output:on_delta(kind, text)
  if kind == 'text' then self._prose_text = (self._prose_text or '') .. text end
end

---@param call table tool_call update
function M:_on_tool_call(call)
  local id = call.toolCallId
  if type(id) ~= 'string' then return end
  local name, input = Tools.for_call(call)
  if self.tools[id] then
    -- The in_progress re-announcement after approval: refresh the input only.
    self.session:finalize_tool_call(id, input)
    self.output:update_tool_input(id, input)
  else
    self:_close_prose()
    local historical = self.replaying
    self.output:begin_assistant_turn()
    self.session:begin_tool_call(id, name)
    self.output:on_content_block_start({ type = 'tool_use', id = id, name = name })
    if not historical then self.output:start_tool_timer(id) end
    self.session:finalize_tool_call(id, input)
    self.output:on_content_block_stop({ type = 'tool_use', id = id, name = name, input = input },
      { historical = historical })
  end
  self.tools[id] = { name = name, input = input }
  if call.status == 'completed' or call.status == 'failed' then self:_on_tool_done(call) end
end

---@param call table tool_call_update
function M:_on_tool_done(call)
  local id = call.toolCallId
  if not self.tools[id] then return end
  if call.status ~= 'completed' and call.status ~= 'failed' then return end
  local text = Tools.result_text(call.content)
  local is_error = call.status == 'failed'
  if text ~= '' or is_error then
    self.output:render_tool_result(id, text, is_error)
    self.session:record_tool_result(id, text, is_error)
  else
    self.output:stop_tool_timer(id)
  end
  self.tools[id] = nil
end

local HANDLERS = {
  agent_message_chunk = function(self, u) self:_on_prose('text', (u.content or {}).text) end,
  agent_thought_chunk = function(self, u) self:_on_prose('thinking', (u.content or {}).text) end,
  user_message_chunk = function(self, u)
    if not self.replaying then return end
    self:_close_prose()
    local text = (u.content or {}).text
    if type(text) == 'string' and text ~= '' then self.output:render_user_turn(text) end
  end,
  tool_call = function(self, u) self:_on_tool_call(u) end,
  tool_call_update = function(self, u) self:_on_tool_done(u) end,
  plan = function(self, u)
    local steps = {}
    for _, e in ipairs(u.entries or {}) do
      table.insert(steps, { step = e.content, status = e.status })
    end
    self.output:render_plan(steps)
  end,
  usage_update = function(self, u)
    if type(u.used) == 'number' then self.session.context_tokens = u.used end
    if type(u.size) == 'number' and u.size > 0 then self.session.context_window = u.size end
  end,
  current_mode_update = function(self, u)
    self.mode_id = u.currentModeId or self.mode_id
    self.session.permission_mode = Modes.to_cc(self.mode_id)
  end,
}

--- Dispatch one session/update. Unknown kinds (available_commands_update,
--- config_option_update, session_info_update, …) are no-ops.
---@param params table
function M:_on_session_update(params)
  if not (self.output and self.session) then return end
  if self.session_id and params.sessionId and params.sessionId ~= self.session_id then return end
  self.session:touch()
  local update = params.update or {}
  local handler = HANDLERS[update.sessionUpdate]
  if handler then handler(self, update) end
  self:_refresh()
end

return M
