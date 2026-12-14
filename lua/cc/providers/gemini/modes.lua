-- cc.nvim permission modes ↔ Gemini CLI approval modes (ACP session modes).
--
-- Gemini has four: default (asks before shell, edits, web and MCP tools),
-- autoEdit (edits auto-approved), yolo (everything auto-approved) and plan
-- (read-only; only offered when plan mode is enabled). cc.nvim's modes
-- are Claude's. Gemini has no classifier, so 'auto' and 'dontAsk' cannot be
-- honored and fall back to 'default', the safe direction.

local M = {}

local TO_GEMINI = {
  default = 'default',
  acceptEdits = 'autoEdit',
  plan = 'plan',
  bypassPermissions = 'yolo',
  auto = 'default',
  dontAsk = 'default',
}

local TO_CC = {
  default = 'default',
  autoEdit = 'acceptEdits',
  plan = 'plan',
  yolo = 'bypassPermissions',
}

--- Gemini mode id for a cc.nvim/Claude permission mode, or a Gemini id
--- given directly. Nil for anything unknown.
---@param mode string?
---@return string?
function M.to_gemini(mode)
  if type(mode) ~= 'string' then return nil end
  if TO_CC[mode] then return mode end
  return TO_GEMINI[mode]
end

--- cc.nvim mode name for a Gemini mode id (what the statusline shows).
---@param id string?
---@return string?
function M.to_cc(id)
  return id and TO_CC[id] or id
end

--- True when `id` is one of the modes the session advertised.
---@param id string
---@param available table[]? `modes.availableModes` from session/new
---@return boolean
function M.offered(id, available)
  if type(available) ~= 'table' then return true end
  for _, m in ipairs(available) do
    if m.id == id then return true end
  end
  return false
end

return M
