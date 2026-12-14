-- cc.nvim permission modes ↔ ACP session modes, for agy and Gemini CLI.
--
-- agy (`agy acp`) offers default, accept-edits, auto (approves edits and
-- safe commands, asks before irreversible ones) and plan. Gemini CLI
-- (`gemini --acp`) offers default, autoEdit, yolo and, when enabled, plan.
-- A cc.nvim mode maps to a list of candidate ids; the first one the session
-- offers wins. 'auto' and 'dontAsk' fall back to 'default' (the safe
-- direction) when nothing closer is offered. bypassPermissions maps only to
-- Gemini CLI's yolo; agy has no such mode (only a launch flag), so there it
-- is refused.

local M = {}

local CANDIDATES = {
  default = { 'default' },
  acceptEdits = { 'accept-edits', 'autoEdit' },
  plan = { 'plan' },
  auto = { 'auto', 'default' },
  dontAsk = { 'default' },
  bypassPermissions = { 'yolo' },
}

local TO_CC = {
  default = 'default',
  ['accept-edits'] = 'acceptEdits',
  autoEdit = 'acceptEdits',
  auto = 'auto',
  plan = 'plan',
  yolo = 'bypassPermissions',
}

--- True when `id` is one of the modes the session advertised. Without a
--- list (not connected yet) everything counts as offered.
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

--- ACP mode id for a cc.nvim mode name (or an ACP id given directly),
--- resolved against the offered modes. Nil when nothing fits.
---@param mode string?
---@param available table[]?
---@return string?
function M.to_acp(mode, available)
  if type(mode) ~= 'string' then return nil end
  local list = CANDIDATES[mode] or (TO_CC[mode] and { mode }) or {}
  if type(available) ~= 'table' then return list[1] end
  for _, id in ipairs(list) do
    if M.offered(id, available) then return id end
  end
  return nil
end

--- cc.nvim mode name for an ACP mode id (what the statusline shows).
---@param id string?
---@return string?
function M.to_cc(id)
  return id and TO_CC[id] or id
end

return M
