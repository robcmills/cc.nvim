-- Gemini provider over ACP: handshake, prompt turns, streamed updates,
-- tool calls, permission requests, cancel, model and mode switches, and
-- local history. The transport is stubbed (write_line collects decoded
-- messages; server messages go through transport:dispatch), so nothing
-- spawns an agent. Message shapes follow agy 1.5.30 (the default) and
-- Gemini CLI 0.73 (the fallback), as captured live.
local helpers = dofile('tests/helpers.lua')
local MiniTest = require('mini.test')
local eq = MiniTest.expect.equality

local T = MiniTest.new_set({ hooks = helpers.shared_child_hooks() })

local function setup(child, ctx_lua)
  child.lua(string.format([==[
    require('cc.config').setup({ provider = 'gemini' })
    local session = require('cc.session').new()
    local output = require('cc.output').new(session, 'cc-test-output')
    local bufnr = output:ensure_buffer()
    vim.api.nvim_set_current_buf(bufnr)
    local inst = { session = session, output = output }
    local ids = {}
    local ctx = vim.tbl_extend('force', {
      instance = inst, session = session, output = output, cwd = '/tmp/gem',
      on_session_id = function(id) table.insert(ids, id) end,
    }, %s)
    local provider = require('cc.providers.gemini').attach(ctx)
    inst.provider, inst.process = provider, provider
    local sent, raw = {}, {}
    provider.transport.alive = true
    provider.transport.write_line = function(_, line)
      table.insert(raw, line)
      table.insert(sent, vim.json.decode(line, { luanil = { object = true, array = true } }))
    end
    _G._raw = raw
    _G._bufnr, _G._session, _G._provider, _G._sent, _G._ids = bufnr, session, provider, sent, ids
    _G._feed = function(msg) provider.transport:dispatch(msg) end
    _G._update = function(u) _G._feed({ method = 'session/update', params = { sessionId = 's-1', update = u } }) end
    _G._last = function(method)
      for i = #sent, 1, -1 do if sent[i].method == method then return sent[i] end end
    end
  ]==], ctx_lua or '{}'))
end

local AGY_MODES = "{ currentModeId = 'default', availableModes = { { id = 'default' }, { id = 'accept-edits' }, { id = 'auto' }, { id = 'plan' } } }"
local CLI_MODES = "{ currentModeId = 'default', availableModes = { { id = 'default' }, { id = 'autoEdit' }, { id = 'yolo' } } }"

local function handshake(child, modes, current_model)
  child.lua(string.format([==[
    _G._provider:_start_protocol()
    _G._feed({ id = _G._sent[1].id, result = { protocolVersion = 1 } })
    local req = _G._last('session/new') or _G._last('session/load')
    _G._feed({ id = req.id, result = {
      sessionId = 's-1',
      models = { currentModelId = %q, availableModels = {
        { modelId = 'gemini-4-neon-high' }, { modelId = 'gemini-4-neon-xhigh' },
        { modelId = 'gemini-4-neon-medium' }, { modelId = 'gemini-4-neon-low' },
      } },
      modes = %s,
    } })
  ]==], current_model or 'gemini-4-neon-high', modes or AGY_MODES))
end

local function text(child)
  return table.concat(child.lua_get('vim.api.nvim_buf_get_lines(_G._bufnr, 0, -1, false)'), '\n')
end

T['handshake'] = MiniTest.new_set()

T['handshake']['initialize then session/new with cwd and no fs capability'] = function()
  setup(_G.child)
  handshake(_G.child)
  local sent = _G.child.lua_get('_G._sent')
  eq(sent[1].method, 'initialize')
  eq(_G.child.lua_get('_G._raw[1]'):find('"clientCapabilities":{}', 1, true) ~= nil, true)
  eq(_G.child.lua_get('_G._raw[2]'):find('"mcpServers":[]', 1, true) ~= nil, true)
  eq(sent[2].method, 'session/new')
  eq(sent[2].params.cwd, '/tmp/gem')
  eq(#sent, 2) -- already in default mode: no set_mode
  eq(_G.child.lua_get('_G._session.id'), 's-1')
  eq(_G.child.lua_get('_G._session.permission_mode'), 'default')
  eq(_G.child.lua_get('_G._ids'), { 's-1' })
end

T['handshake']['acceptEdits maps to agy accept-edits'] = function()
  setup(_G.child, "{ permission_mode = 'acceptEdits' }")
  handshake(_G.child)
  eq(_G.child.lua_get("_G._last('session/set_mode').params.modeId"), 'accept-edits')
end

T['handshake']['acceptEdits maps to autoEdit on Gemini CLI'] = function()
  setup(_G.child, "{ permission_mode = 'acceptEdits' }")
  handshake(_G.child, CLI_MODES)
  eq(_G.child.lua_get("_G._last('session/set_mode').params.modeId"), 'autoEdit')
end

T['handshake']['auto maps to agy auto'] = function()
  setup(_G.child, "{ permission_mode = 'auto' }")
  handshake(_G.child)
  eq(_G.child.lua_get("_G._last('session/set_mode').params.modeId"), 'auto')
end

T['handshake']['auto stays default on Gemini CLI'] = function()
  setup(_G.child, "{ permission_mode = 'auto' }")
  handshake(_G.child, CLI_MODES)
  eq(_G.child.lua_get("_G._last('session/set_mode')"), vim.NIL)
end

T['handshake']['a configured model the agent is not on goes over session/set_model'] = function()
  setup(_G.child, "{ model = 'gemini-4-neon-low' }")
  handshake(_G.child)
  eq(_G.child.lua_get("_G._last('session/set_model').params.modelId"), 'gemini-4-neon-low')
end

T['handshake']['spawn-time effort picks the sibling slug'] = function()
  setup(_G.child, "{ effort = 'low' }")
  handshake(_G.child)
  eq(_G.child.lua_get("_G._last('session/set_model').params.modelId"), 'gemini-4-neon-low')
end

T['handshake']['spawn passes no model flag'] = function()
  setup(_G.child)
  local args = _G.child.lua_get([==[(function()
    local got
    _G._provider.transport.spawn = function(_, cmd, args) got = { cmd, args } end
    _G._provider._start_protocol = function() end
    _G._provider:spawn()
    return got
  end)()]==])
  eq(args, { 'agy', { 'acp' } })
end

T['handshake']['resume uses session/load and replays history'] = function()
  setup(_G.child, "{ resume_id = 's-1' }")
  _G.child.lua([==[
    _G._provider:_start_protocol()
    _G._feed({ id = _G._sent[1].id, result = {} })
    _G._update({ sessionUpdate = 'user_message_chunk', content = { type = 'text', text = 'old question' } })
    _G._update({ sessionUpdate = 'agent_message_chunk', content = { type = 'text', text = 'old answer' } })
    _G._feed({ id = _G._last('session/load').id, result = {} })
  ]==])
  eq(_G.child.lua_get("_G._last('session/load').params.sessionId"), 's-1')
  local out = text(_G.child)
  eq(out:find('old question', 1, true) ~= nil, true)
  eq(out:find('old answer', 1, true) ~= nil, true)
end

T['turn'] = MiniTest.new_set()

T['turn']['prompts queue until the session exists, then stream and finish'] = function()
  setup(_G.child)
  _G.child.lua([==[
    _G._session:add_user_turn('hi')
    _G._provider:send('hi')
  ]==])
  handshake(_G.child)
  _G.child.lua([==[
    _G._update({ sessionUpdate = 'agent_message_chunk', content = { type = 'text', text = 'pon' } })
    _G._update({ sessionUpdate = 'agent_message_chunk', content = { type = 'text', text = 'g' } })
    _G._feed({ id = _G._last('session/prompt').id, result = { stopReason = 'end_turn',
      usage = { inputTokens = 100, outputTokens = 5, cachedReadTokens = 40, totalTokens = 105 } } })
  ]==])
  local req = _G.child.lua_get("_G._last('session/prompt')")
  eq(req.params.prompt, { { type = 'text', text = 'hi' } })
  eq(text(_G.child):find('pong', 1, true) ~= nil, true)
  eq(_G.child.lua_get('_G._session.turn_active'), false)
  eq(_G.child.lua_get('_G._session:last_assistant_text()'), 'pong')
end

T['turn']['interrupt sends session/cancel and renders the cancelled turn'] = function()
  setup(_G.child)
  handshake(_G.child)
  _G.child.lua([==[
    _G._session:add_user_turn('long')
    _G._provider:send('long')
    _G._ret = _G._provider:interrupt()
    _G._feed({ id = _G._last('session/prompt').id, result = { stopReason = 'cancelled' } })
  ]==])
  eq(_G.child.lua_get('_G._ret'), true)
  local cancel = _G.child.lua_get("_G._last('session/cancel')")
  eq(cancel.id, nil)
  eq(cancel.params.sessionId, 's-1')
  eq(_G.child.lua_get('_G._session.turn_active'), false)
end

T['turn']['interrupt with no prompt in flight is a no-op'] = function()
  setup(_G.child)
  handshake(_G.child)
  eq(_G.child.lua_get('_G._provider:interrupt()'), vim.NIL)
end

T['tools'] = MiniTest.new_set()

T['tools']['shell call renders as Bash with its result'] = function()
  setup(_G.child)
  handshake(_G.child)
  _G.child.lua([==[
    _G._update({ sessionUpdate = 'tool_call', toolCallId = 't1', status = 'in_progress',
      title = 'echo hello', kind = 'execute', content = {} })
    _G._update({ sessionUpdate = 'tool_call_update', toolCallId = 't1', status = 'completed',
      content = { { type = 'content', content = { type = 'text', text = 'hello' } } } })
  ]==])
  eq(_G.child.lua_get("_G._session.tool_calls['t1'].name"), 'Bash')
  eq(_G.child.lua_get("_G._session.tool_calls['t1'].result"), 'hello')
end

T['tools']['agy shell call takes the command from rawInput.CommandLine'] = function()
  local input = _G.child.lua_get([==[select(2, require('cc.providers.gemini.tools').for_call({
    kind = 'execute', title = 'summary', rawInput = { CommandLine = 'ls -la', WaitMsBeforeAsync = 5000 } }))]==])
  eq(input.command, 'ls -la')
end

T['tools']['agy permission options (allow/deny, no always) still answer an always choice'] = function()
  local picked = _G.child.lua_get([==[require('cc.providers.gemini.permission').pick_option({
    { optionId = 'allow', kind = 'allow_once' }, { optionId = 'deny', kind = 'reject_once' } }, 'allow', 'allow_always')]==])
  eq(picked, 'allow')
end

T['tools']['edit diff maps to Edit old/new strings'] = function()
  local tools = _G.child.lua_get([==[(function()
    local name, input = require('cc.providers.gemini.tools').for_call({ kind = 'edit', title = 'f.txt',
      content = { { type = 'diff', path = '/tmp/f.txt', oldText = 'a', newText = 'b' } } })
    return { name = name, input = input }
  end)()]==])
  eq(tools.name, 'Edit')
  eq(tools.input, { file_path = '/tmp/f.txt', old_string = 'a', new_string = 'b' })
end

T['permissions'] = MiniTest.new_set()

local function stub_prompt(child, behavior, variant)
  child.lua(string.format([==[
    package.loaded['cc.permission_prompt'] = nil
    require('cc.permission_prompt').ask = function(tool_name, input, cb)
      _G._asked = { tool_name = tool_name, input = input }
      cb(%q, %q)
    end
  ]==], behavior, variant))
end

local OPTIONS = [==[{
  { optionId = 'proceed_always', name = 'Allow for this session', kind = 'allow_always' },
  { optionId = 'proceed_once', name = 'Allow', kind = 'allow_once' },
  { optionId = 'cancel', name = 'Reject', kind = 'reject_once' },
}]==]

local function ask(child)
  child.lua(string.format([==[
    _G._feed({ id = 9, method = 'session/request_permission', params = { sessionId = 's-1',
      options = %s, toolCall = { toolCallId = 't1', status = 'pending', title = 'rm -rf x', kind = 'execute' } } })
  ]==], OPTIONS))
  local sent = child.lua_get('_G._sent')
  return sent[#sent]
end

T['permissions']['allow once answers with the allow_once option id'] = function()
  setup(_G.child)
  handshake(_G.child)
  stub_prompt(_G.child, 'allow', 'allow_once')
  local resp = ask(_G.child)
  eq(resp.id, 9)
  eq(resp.result.outcome, { outcome = 'selected', optionId = 'proceed_once' })
  eq(_G.child.lua_get('_G._asked.tool_name'), 'Bash')
  eq(_G.child.lua_get('_G._asked.input.command'), 'rm -rf x')
end

T['permissions']['allow always picks the allow_always option'] = function()
  setup(_G.child)
  handshake(_G.child)
  stub_prompt(_G.child, 'allow', 'allow_always')
  eq(ask(_G.child).result.outcome.optionId, 'proceed_always')
end

T['permissions']['deny picks reject_once'] = function()
  setup(_G.child)
  handshake(_G.child)
  stub_prompt(_G.child, 'deny', 'deny')
  eq(ask(_G.child).result.outcome.optionId, 'cancel')
end

T['permissions']['interrupt answers open requests cancelled'] = function()
  setup(_G.child)
  handshake(_G.child)
  _G.child.lua([==[
    package.loaded['cc.permission_prompt'] = nil
    require('cc.permission_prompt').ask = function() return { dismiss = function() end } end
    _G._session:add_user_turn('x')
    _G._provider:send('x')
  ]==])
  ask(_G.child)
  _G.child.lua('_G._provider:interrupt()')
  local sent = _G.child.lua_get('_G._sent')
  local answered
  for _, m in ipairs(sent) do if m.id == 9 and m.result then answered = m end end
  eq(answered.result.outcome, { outcome = 'cancelled' })
end

T['switches'] = MiniTest.new_set()

T['switches']['set_model sends session/set_model'] = function()
  setup(_G.child)
  handshake(_G.child)
  _G.child.lua("_G._provider:set_model('gemini-4-neon')")
  eq(_G.child.lua_get("_G._last('session/set_model').params"), { sessionId = 's-1', modelId = 'gemini-4-neon' })
  eq(_G.child.lua_get('_G._session.model'), 'gemini-4-neon')
end

T['switches']['set_permission_mode maps bypassPermissions to yolo on Gemini CLI'] = function()
  setup(_G.child)
  handshake(_G.child, CLI_MODES)
  _G.child.lua([==[
    _G._provider:set_permission_mode('bypassPermissions')
    _G._feed({ id = _G._last('session/set_mode').id, result = {} })
  ]==])
  eq(_G.child.lua_get("_G._last('session/set_mode').params.modeId"), 'yolo')
  eq(_G.child.lua_get('_G._session.permission_mode'), 'bypassPermissions')
end

T['switches']['plan is refused when the session does not offer it'] = function()
  setup(_G.child)
  handshake(_G.child, CLI_MODES)
  eq(_G.child.lua_get("_G._provider:set_permission_mode('plan')"), vim.NIL)
end

T['switches']['bypassPermissions is refused on agy'] = function()
  setup(_G.child)
  handshake(_G.child)
  eq(_G.child.lua_get("_G._provider:set_permission_mode('bypassPermissions')"), vim.NIL)
end

T['switches']['effort switches the model-slug suffix'] = function()
  setup(_G.child)
  handshake(_G.child)
  eq(_G.child.lua_get("_G._provider:set_effort('xhigh')"), true)
  eq(_G.child.lua_get("_G._last('session/set_model').params.modelId"), 'gemini-4-neon-xhigh')
  _G.child.lua("_G._provider:set_effort('max')")
  eq(_G.child.lua_get("_G._last('session/set_model').params.modelId"), 'gemini-4-neon-xhigh')
  _G.child.lua("_G._provider:set_effort('low')")
  eq(_G.child.lua_get('_G._session.model'), 'gemini-4-neon-low')
end

T['switches']['effort is refused for a model without variants'] = function()
  setup(_G.child, "{ model = 'gemini-4-neon' }")
  handshake(_G.child, CLI_MODES, 'gemini-4-neon')
  eq(_G.child.lua_get("_G._provider:set_effort('high')"), false)
end

T['history'] = MiniTest.new_set()

T['history']['lists transcripts with cwd from projects.json'] = function()
  local entries = _G.child.lua_get([==[(function()
    local dir = vim.fn.tempname() .. '/.gemini'
    vim.fn.mkdir(dir .. '/tmp/proj/chats', 'p')
    vim.fn.writefile({ vim.json.encode({ projects = { ['/work/proj'] = 'proj' } }) }, dir .. '/projects.json')
    vim.fn.writefile({
      vim.json.encode({ sessionId = 'abcd1234-0000-0000-0000-000000000000', kind = 'main' }),
      vim.json.encode({ type = 'user', content = { { text = '<session_context>\nx' } } }),
      vim.json.encode({ type = 'user', content = { { text = 'fix the bug' } } }),
    }, dir .. '/tmp/proj/chats/session-2026-12-14T10-00-abcd1234.jsonl')
    local list = require('cc.providers.gemini.history').list(dir)
    return vim.tbl_map(function(e) return { e.session_id, e.title, e.cwd, e.provider } end, list)
  end)()]==])
  eq(entries, { { 'abcd1234-0000-0000-0000-000000000000', 'fix the bug', '/work/proj', 'gemini' } })
end

T['history']['agy (the default) lists nothing; Gemini CLI commands read transcripts'] = function()
  eq(_G.child.lua_get("require('cc.providers.gemini').is_gemini_cli({ cmd = 'agy', args = { 'acp' } })"), false)
  eq(_G.child.lua_get(
    "require('cc.providers.gemini').is_gemini_cli({ cmd = 'op-agent', args = { 'GEMINI_API_KEY', '--', 'gemini', '--acp' } })"
  ), true)
end

T['registry'] = MiniTest.new_set()

T['registry']['gemini model names infer the gemini provider'] = function()
  eq(_G.child.lua_get("require('cc.providers').infer_from_model('gemini-4-neon')"), 'gemini')
  eq(_G.child.lua_get("require('cc.providers').get('gemini').name"), 'gemini')
end

return T
