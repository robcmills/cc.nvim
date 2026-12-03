-- E2E: the echoed prompt is bottom-aligned in the output window on submit.
--
-- A prompt longer than a few rows grows the prompt window (autosize), which
-- shrinks the output window. Submit renders the echo and anchors the output
-- (`Gzb`) while it is still short, then clears the prompt and autosize grows
-- the output back. Vim keeps the output's cursor near its screen row rather
-- than bottom-aligning it, so a long wrapped prompt line that filled the
-- short window ended up at the top of the tall one with empty rows below,
-- until the agent's first streamed line re-anchored it.

local h = dofile('tests/e2e/harness.lua')
local MiniTest = require('mini.test')

local T = MiniTest.new_set({
  hooks = {
    pre_case = function() _G.child = nil end,
    post_case = function()
      if _G.child then pcall(function() _G.child:close() end); _G.child = nil end
    end,
  },
})

--- Open a session whose prior output overflows the window, then make the
--- instance accept a new prompt: fake_claude has exited, so force liveness
--- and swallow the provider send.
local function open_idle(child, setup_opts)
  h.open_with_fixture(child, 'many_lines', setup_opts)
  if not h.wait_for_session_end(child, 8000) then error('initial session did not end') end
  child:sleep(150)
  child:lua([[
    local cc = require('cc')
    cc.set_fold_level(99)
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      local inst = cc.find_instance(b)
      if inst and inst.process then
        inst.process.alive = true
        inst.process.write = function() end
        if inst.provider then inst.provider.send = function() end end
        inst.session.turn_active = false
        inst.session.is_streaming = false
      end
    end
  ]])
  child:sleep(100)
end

--- The instance's { output = winid, prompt = winid }. Looked up through cc
--- rather than bufnr(name): bufnr() pattern-matches, and 'cc-nvim-prompt'
--- also matches the output buffer's path in a worktree named after it.
local function wins(child)
  return child:lua([[
    local cc = require('cc')
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      local inst = cc.find_instance(b)
      if inst then return { output = inst.output.winid, prompt = inst.prompt_winid } end
    end
  ]])
end

--- `count` prompt lines, each `words` words long (0 → short lines).
local function prompt_lines(count, words)
  local lines = {}
  for i = 1, count do
    lines[i] = 'prompt line ' .. i .. string.rep(' word', words)
  end
  return lines
end

--- Assert the output is bottom-aligned: last line visible, cursor on it, and
--- a fresh `Gzb` would not move the view (so no empty rows below the tail
--- that the content above could have filled).
local function assert_bottom_aligned(child, winid)
  local v = child:viewport(winid)
  local fresh = child:lua([[
    local w = ...
    return vim.api.nvim_win_call(w, function()
      local saved = vim.fn.winsaveview()
      vim.cmd('normal! Gzb')
      local top = vim.fn.line('w0')
      vim.fn.winrestview(saved)
      return top
    end)
  ]], { winid })
  local info = h.dump_viewport(child, winid)
  if v.botline ~= v.last_line then error('last line not visible: ' .. info, 2) end
  if v.cursor_line ~= v.last_line then error('cursor not on last line: ' .. info, 2) end
  if v.topline ~= fresh then
    error(string.format('not bottom-aligned (Gzb topline %d): %s', fresh, info), 2)
  end
end

--- Type the prompt into the prompt window in insert mode (TextChangedI
--- drives autosize), then submit with <Esc><CR> as a keyboard user does.
local function submit_by_keys(child, lines)
  child:lua('vim.api.nvim_set_current_win(...)', { wins(child).prompt })
  child:keys('i' .. table.concat(lines, '<CR>'))
  child:sleep(50)
  child:redraw()
  child:keys('<Esc><CR>')
  child:sleep(100)
end

--- Jarvis Voice's path: focus_prompt() from the output window, text arrives
--- in insert mode, then the prompt is submitted through cc.submit().
local function submit_programmatically(child, lines)
  child:lua('vim.api.nvim_set_current_win(...)', { wins(child).output })
  child:lua([[ assert(require('cc').focus_prompt()) ]])
  child:sleep(20)
  child:keys(table.concat(lines, '<CR>'))
  child:sleep(50)
  child:redraw()
  child:lua([[ require('cc').submit() ]])
  child:sleep(100)
end

local CASES = {
  { name = 'keys_short_lines', submit = submit_by_keys, count = 20, words = 0 },
  { name = 'keys_long_wrapped', submit = submit_by_keys, count = 3, words = 300 },
  { name = 'programmatic_short_lines', submit = submit_programmatically, count = 20, words = 0 },
  { name = 'programmatic_long_wrapped', submit = submit_programmatically, count = 3, words = 300 },
}

for _, c in ipairs(CASES) do
  T[c.name] = function()
    _G.child = h.spawn({ lines = 45, columns = 100 })
    open_idle(_G.child)
    local w = wins(_G.child)
    c.submit(_G.child, prompt_lines(c.count, c.words))
    -- Submitted: the echo was rendered and the prompt shrank back.
    MiniTest.expect.equality(_G.child:lua('return vim.api.nvim_win_get_height(...)', { w.prompt }), 10)
    local tail = _G.child:lua([[
      local b = vim.api.nvim_win_get_buf(...)
      return vim.api.nvim_buf_get_lines(b, -2, -1, false)[1]
    ]], { w.output })
    MiniTest.expect.equality(vim.startswith(tail, '  prompt line ' .. c.count), true)
    assert_bottom_aligned(_G.child, w.output)
  end
end

-- Rob runs with the turn-end jump on: the view sits at the last message's
-- start (not tailing) when he dictates. Submit must still bottom-align.
T['programmatic_long_wrapped_after_turn_end_jump'] = function()
  _G.child = h.spawn({ lines = 45, columns = 100 })
  open_idle(_G.child, { jump_to_last_message_on_turn_end = true })
  local w = wins(_G.child)
  submit_programmatically(_G.child, prompt_lines(3, 300))
  assert_bottom_aligned(_G.child, w.output)
end

return T
