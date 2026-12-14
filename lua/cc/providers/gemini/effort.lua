-- cc /effort levels → agy model slugs. agy encodes thinking level as a
-- model-id suffix (gemini-4-neon-high, -xhigh, -medium, -low); switching
-- effort is a session/set_model to the sibling slug. Gemini CLI models
-- carry no suffix, so there the switch is refused.

local M = {}

local LEVEL = { low = 'low', medium = 'medium', high = 'high', xhigh = 'xhigh', max = 'xhigh', auto = 'high' }
local SUFFIXES = { '-xhigh', '-medium', '-high', '-low' }

--- Model id without its effort suffix.
---@param model string
---@return string base, boolean had_suffix
function M.base(model)
  for _, s in ipairs(SUFFIXES) do
    if model:sub(-#s) == s then return model:sub(1, -#s - 1), true end
  end
  return model, false
end

--- The effort level a slug encodes, or nil.
---@param model string?
---@return string?
function M.level(model)
  if type(model) ~= 'string' then return nil end
  local base, had = M.base(model)
  return had and model:sub(#base + 2) or nil
end

---@param id string
---@param available table[]? `models.availableModels`
local function offered(id, available)
  if type(available) ~= 'table' then return true end
  for _, m in ipairs(available) do
    if m.modelId == id then return true end
  end
  return false
end

--- Sibling slug of `model` at `effort`; nil plus a reason when there is none.
---@param model string?
---@param effort string
---@param available table[]?
---@return string? slug, string? err
function M.slug(model, effort, available)
  local level = LEVEL[effort]
  if not level then return nil, 'unknown effort ' .. tostring(effort) end
  if type(model) ~= 'string' then return nil, 'no model to apply effort to' end
  local base, had = M.base(model)
  if not had then return nil, model .. ' has no effort variants' end
  local id = base .. '-' .. level
  if not offered(id, available) then return nil, id .. ' is not offered' end
  return id
end

return M
