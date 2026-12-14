-- Gemini session history from local transcripts, no subprocess.
--
-- Layout (Gemini CLI 0.73): <home>/.gemini/projects.json maps a project
-- root to a short id; transcripts live at
-- <home>/.gemini/tmp/<short id>/chats/session-<YYYY-MM-DDTHH-MM>-<id8>.jsonl.
-- The first line is metadata with the full sessionId; then message records
-- (`type` user|gemini, `content` a list of parts). The first user record
-- is Gemini's own <session_context> preamble and is skipped for titles.

local uv = vim.uv or vim.loop

local M = {}

--- Gemini's state dir for a GEMINI_CLI_HOME (nil → $HOME).
---@param home string?
---@return string
function M.gemini_dir(home)
  return (home and home ~= '' and home or vim.env.HOME) .. '/.gemini'
end

---@param path string
---@return table?
local function read_json(path)
  local f = io.open(path, 'r')
  if not f then return nil end
  local ok, data = pcall(vim.json.decode, f:read('*a'), { luanil = { object = true, array = true } })
  f:close()
  return ok and data or nil
end

--- short id → project root.
---@param dir string gemini dir
---@return table<string, string>
function M.project_roots(dir)
  local roots = {}
  for root, id in pairs((read_json(dir .. '/projects.json') or {}).projects or {}) do
    roots[id] = root
  end
  return roots
end

---@param record table
---@return string?
function M.user_text(record)
  if record.type ~= 'user' then return nil end
  local content = record.content
  if type(content) == 'string' then return content end
  local parts = {}
  for _, p in ipairs(type(content) == 'table' and content or {}) do
    if type(p) == 'table' and type(p.text) == 'string' then table.insert(parts, p.text) end
  end
  local text = table.concat(parts, '\n')
  if text == '' or text:match('^<session_context>') then return nil end
  return text
end

--- Metadata and title of one transcript; nil when unreadable.
---@param path string
---@return { session_id: string, title: string }?
function M.read_entry(path)
  local f = io.open(path, 'r')
  if not f then return nil end
  local meta, title
  for line in f:lines() do
    local ok, rec = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
    if ok and type(rec) == 'table' then
      if not meta then meta = rec end
      title = title or M.user_text(rec)
      if title then break end
    end
  end
  f:close()
  if not (meta and type(meta.sessionId) == 'string') then return nil end
  return { session_id = meta.sessionId, title = title and title:gsub('\n', ' '):sub(1, 120) or '(empty)' }
end

--- Every main-session transcript under `dir`, newest first.
---@param dir string gemini dir
---@return cc.HistoryEntry[]
function M.list(dir)
  local roots, entries = M.project_roots(dir), {}
  for _, path in ipairs(vim.fn.glob(dir .. '/tmp/*/chats/session-*.jsonl', false, true)) do
    local entry = M.read_entry(path)
    local stat = uv.fs_stat(path)
    if entry then
      entry.cwd = roots[vim.fn.fnamemodify(path, ':h:h:t')]
      entry.mtime = stat and stat.mtime.sec or 0
      entry.path = path
      entry.provider = 'gemini'
      table.insert(entries, entry)
    end
  end
  table.sort(entries, function(a, b) return a.mtime > b.mtime end)
  return entries
end

return M
