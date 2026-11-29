-- Search (issue #33, FR-50).
-- One query drives every window: the search box calls C_Container.SetItemSearch(text) so the
-- client's own bag buttons agree with ours, and we filter our drawn items with
-- ItemButtonUtil.GetItemContextMatchResultForItem — the same predicate Blizzard's
-- BagSearch_OnTextChanged uses. Nothing is persisted (FR-109): the query lives in memory and
-- dies on reload. When the client matcher cannot decide (off the client, or a build without it)
-- we fall back to a substring match on the item's own fields so search always has a visible
-- effect instead of silently matching everything.

local _, addon = ...

---@class Search: BoSModule
local search = addon:NewModule('Search')

local client = addon:GetModule('Client')

local text = ''

--- True when `query` (already lowercased) is found in any of the item's own searchable fields.
---@param item table
---@param query string
---@return boolean
local function itemMatchesText(item, query)
  if item.name and item.name:lower():find(query, 1, true) then return true end
  if item.type and item.type:lower():find(query, 1, true) then return true end
  if item.subtype and item.subtype:lower():find(query, 1, true) then return true end
  return false
end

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

--- True when the item matches the active query. With no query every item matches.
--- Reuses the client's matcher (FR-50) when it can decide; otherwise falls back to a
-- substring match on the item's own fields so search always has a visible effect.
---@param item BoSItem?
---@return boolean
function search.Matches(item)
  if not text or text == '' then return true end
  if not item then return true end

  if client.has('searchMatcher') and item.bagID and item.slot then
    local ok, result = pcall(function()
      return ItemButtonUtil.GetItemContextMatchResultForItem(ItemLocation:CreateFromBagAndSlot(item.bagID, item.slot))
    end)
    -- `Enum.ItemContextMatchResult` is not exposed on this client, so treat any non-nil,
    -- non-zero result as a match and nil/0 as no match.
    if ok and result ~= nil and result ~= 0 then return true end
  end

  return itemMatchesText(item, text:lower())
end

return search
