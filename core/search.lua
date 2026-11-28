-- Search (issue #33, FR-50).
-- One query drives every window: the search box calls C_Container.SetItemSearch(text) so the
-- client's own bag buttons agree with ours, and we filter our drawn items with
-- ItemButtonUtil.GetItemContextMatchResultForItem — the same predicate Blizzard's
-- BagSearch_OnTextChanged uses. Nothing is persisted (FR-109): the query lives in memory and
-- dies on reload. When the client matcher is absent (off the client, or a build without it)
-- every item matches, so the addon degrades to showing everything instead of nothing.

local _, addon = ...

---@class Search: BoSModule
local search = addon:NewModule('Search')

local client = addon:GetModule('Client')

local text = ''

--- Set the active query. Returns true when the query actually changed.
---@param newText string?
---@return boolean changed
function search.Set(newText)
  newText = newText or ''
  if newText == text then return false end
  text = newText
  if C_Container and C_Container.SetItemSearch then
    pcall(function() C_Container.SetItemSearch(text) end)
  end
  return true
end

---@return string
function search.Get()
  return text
end

--- True when the item matches the active query. With no query, or without the client matcher,
-- every item matches.
---@param item BoSItem?
---@return boolean
function search.Matches(item)
  if not text or text == '' then return true end
  if not item or not item.bagID then return true end
  if not client.has('searchMatcher') then return true end
  local ok, result = pcall(function()
    return ItemButtonUtil.GetItemContextMatchResultForItem(ItemLocation:CreateFromBagAndSlot(item.bagID, item.slot))
  end)
  if not ok then return true end
  local NONE = Enum and Enum.ItemContextMatchResult and Enum.ItemContextMatchResult.None or 0
  return result ~= NONE
end

return search
