-- ACP tool calls → the shared renderer's tool names and inputs.
--
-- Gemini's tool_call carries a kind, a human title (for shell, the command
-- itself), locations, and content blocks (text, or a diff for edits); agy
-- adds rawInput. Inputs are rebuilt from those fields in the shape the
-- matching Claude tool renders.

local M = {}

local function first_path(call)
  local loc = type(call.locations) == 'table' and call.locations[1] or nil
  return type(loc) == 'table' and loc.path or nil
end

local function first_diff(call)
  for _, block in ipairs(type(call.content) == 'table' and call.content or {}) do
    if type(block) == 'table' and block.type == 'diff' then return block end
  end
  return nil
end

local function title(call)
  return type(call.title) == 'string' and call.title or ''
end

local BY_KIND = {
  execute = function(call)
    -- agy sends the command in rawInput.CommandLine; Gemini CLI in the title.
    local raw = type(call.rawInput) == 'table' and call.rawInput.CommandLine or nil
    return 'Bash', { command = type(raw) == 'string' and raw or title(call), _display_summary = false }
  end,
  read = function(call) return 'Read', { file_path = first_path(call) or title(call) } end,
  search = function(call) return 'Grep', { pattern = title(call) } end,
  fetch = function(call) return 'WebFetch', { url = title(call) } end,
  edit = function(call)
    local diff = first_diff(call)
    if not diff then return 'Edit', { file_path = first_path(call) or title(call) } end
    return 'Edit', {
      file_path = diff.path,
      old_string = type(diff.oldText) == 'string' and diff.oldText or '',
      new_string = type(diff.newText) == 'string' and diff.newText or '',
    }
  end,
}

--- Tool name and input for an ACP tool_call.
---@param call table
---@return string name, table input
function M.for_call(call)
  local build = BY_KIND[call.kind]
  if build then return build(call) end
  local kind = type(call.kind) == 'string' and call.kind or 'tool'
  return kind:sub(1, 1):upper() .. kind:sub(2), { description = title(call) }
end

--- Plain text from a tool call's content blocks; diffs are left out (the
--- input already shows them).
---@param content table?
---@return string
function M.result_text(content)
  local parts = {}
  for _, block in ipairs(type(content) == 'table' and content or {}) do
    local inner = type(block) == 'table' and block.content or nil
    if block.type == 'content' and type(inner) == 'table' and type(inner.text) == 'string' then
      table.insert(parts, inner.text)
    end
  end
  return table.concat(parts, '\n')
end

return M
