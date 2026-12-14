-- Agent Client Protocol transport: newline-delimited JSON-RPC 2.0 over a
-- subprocess's stdio. Owns the process, request correlation, and the raw
-- wire tee. It knows nothing about sessions or rendering; the owner gets
-- every server request and notification through `on_message`.
--
-- The process starts in its own process group (`detached`) so close() can
-- signal the whole tree: a launcher such as `op-agent … -- gemini --acp`
-- runs the agent as a grandchild that a plain SIGTERM to the launcher
-- would leave behind.

local Parser = require('cc.parser')

local uv = vim.uv or vim.loop

local M = {}

---@class cc.AcpTransport
---@field label string name used in notices ('gemini')
---@field alive boolean
---@field pid integer?
---@field pending table<integer, fun(result: table?, err: table?)>
local Transport = {}
Transport.__index = Transport

---@param opts { label: string, on_message: fun(msg: table), on_exit: fun(code: integer, signal: integer) }
---@return cc.AcpTransport
function M.new(opts)
  return setmetatable({
    label = opts.label,
    on_message = opts.on_message,
    on_exit = opts.on_exit,
    alive = false,
    parser = Parser.new(),
    next_id = 0,
    pending = {},
    stderr_tail = {},
  }, Transport)
end

--- Environment for the child: Neovim's own environment with `extra` laid
--- over it. uv.spawn replaces the environment wholesale when given one.
---@param extra table<string, string>?
---@return string[]?
function M.environ(extra)
  if not extra or next(extra) == nil then return nil end
  local env = vim.fn.environ()
  for k, v in pairs(extra) do env[k] = v end
  local list = {}
  for k, v in pairs(env) do table.insert(list, k .. '=' .. v) end
  return list
end

---@param cmd string
---@param args string[]
---@param cwd string
---@param env table<string, string>?
function Transport:spawn(cmd, args, cwd, env)
  self.stdin, self.stdout, self.stderr = uv.new_pipe(false), uv.new_pipe(false), uv.new_pipe(false)
  local handle, pid = uv.spawn(cmd, {
    args = args, cwd = cwd, env = M.environ(env), detached = true,
    stdio = { self.stdin, self.stdout, self.stderr },
  }, function(code, signal)
    vim.schedule(function()
      self.alive = false
      self:fail_pending(self.label .. ' exited')
      if self.on_exit then self.on_exit(code, signal) end
    end)
  end)
  if not handle then
    self:_close_pipes()
    error(('cc.nvim: failed to spawn %s (%s): %s'):format(self.label, cmd, tostring(pid)))
  end
  self.handle, self.pid, self.alive = handle, pid, true
  self.stdout:read_start(function(err, data) self:_on_stdout(err, data) end)
  self.stderr:read_start(function(_, data)
    if not data then return end
    table.insert(self.stderr_tail, data)
    if #self.stderr_tail > 20 then table.remove(self.stderr_tail, 1) end
  end)
end

function Transport:_on_stdout(err, data)
  if err then
    vim.schedule(function()
      vim.notify(('cc.nvim: %s stdout read error: %s'):format(self.label, err), vim.log.levels.ERROR)
    end)
    return
  end
  if not data then return end
  if self.tee_fd then uv.fs_write(self.tee_fd, data) end
  local messages = self.parser:feed(data)
  if #messages == 0 then return end
  vim.schedule(function()
    for _, msg in ipairs(messages) do self:dispatch(msg) end
  end)
end

--- Route one decoded message: responses settle their request; everything
--- else (server requests and notifications) goes to the owner.
---@param msg table
function Transport:dispatch(msg)
  if type(msg) ~= 'table' then return end
  if msg.method == nil and msg.id ~= nil then
    local cb = self.pending[msg.id]
    self.pending[msg.id] = nil
    if cb then cb(msg.result, msg.error) end
    return
  end
  if msg.method ~= nil and self.on_message then self.on_message(msg) end
end

--- Write one JSON line. Tests replace this.
---@param line string
function Transport:write_line(line)
  if not (self.alive and self.stdin) then return end
  self.stdin:write(line .. '\n')
end

---@param method string
---@param params table?
---@param cb fun(result: table?, err: table?)?
---@return integer id
function Transport:request(method, params, cb)
  self.next_id = self.next_id + 1
  if cb then self.pending[self.next_id] = cb end
  self:write_line(vim.json.encode({ jsonrpc = '2.0', id = self.next_id, method = method, params = params }))
  return self.next_id
end

---@param method string
---@param params table?
function Transport:notify(method, params)
  self:write_line(vim.json.encode({ jsonrpc = '2.0', method = method, params = params }))
end

---@param id any server request id, echoed verbatim
---@param result table
function Transport:respond(id, result)
  self:write_line(vim.json.encode({ jsonrpc = '2.0', id = id, result = result }))
end

---@param id any
---@param code integer
---@param message string
function Transport:respond_error(id, code, message)
  self:write_line(vim.json.encode({ jsonrpc = '2.0', id = id, error = { code = code, message = message } }))
end

function Transport:fail_pending(reason)
  local pending = self.pending
  self.pending = {}
  for _, cb in pairs(pending) do pcall(cb, nil, { code = -1, message = reason }) end
end

function Transport:is_alive() return self.alive end

--- SIGTERM the process group, falling back to the pid alone.
function Transport:close()
  if self.alive and self.pid then
    if not pcall(uv.kill, -self.pid, 'sigterm') then pcall(uv.kill, self.pid, 'sigterm') end
  end
  self:_close_pipes()
  self.alive = false
  self.pending = {}
end

function Transport:_close_pipes()
  for _, pipe in ipairs({ self.stdin, self.stdout, self.stderr }) do
    if pipe and not pipe:is_closing() then pipe:close() end
  end
  self.stdin, self.stdout, self.stderr = nil, nil, nil
end

---@param path string
function Transport:start_dump(path)
  self:stop_dump()
  self.tee_fd = uv.fs_open(path, 'w', 438)
end

function Transport:stop_dump()
  if self.tee_fd then uv.fs_close(self.tee_fd) end
  self.tee_fd = nil
end

M.Transport = Transport
return M
