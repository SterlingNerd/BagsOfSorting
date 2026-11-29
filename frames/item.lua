-- Phase 8, item buttons. Pooled (FR-42), built from the client's own bag pieces so a skinning
-- addon the user already runs reaches our bags with no code from us (FR-49, docs/07 Q16).
--
-- Each button carries a wrapper frame whose ID is the real container index, because
-- ContainerFrameItemButtonMixin:GetBagID() falls back to GetParent():GetID() and every stock
-- handler (click, drag, tooltip, modified click, stack split) resolves the real slot from
-- bagID+slot. That is why normal item interaction is unchanged (FR-60, AC-60): we are running
-- Blizzard's own handlers on our own buttons, not reimplementing them.

local _, addon = ...

---@class ItemFrames: BoSModule
local itemFrames = addon:NewModule('ItemFrames')

local constants = addon:GetModule('Constants')
local pool = addon:GetModule('Pool')
local dropdown = addon:GetModule('Dropdown')
local db = addon:GetModule('DB')
local pipeline = addon:GetModule('Pipeline')
local search = addon:GetModule('Search')

-- Blizzard dims non-matching search results instead of hiding them; match that look.
local SEARCH_DIM_ALPHA = 0.35

local SIZE = constants.BUTTON_SIZE

local buttonCount = 0

---@class BoSItemEntry
---@field parent Frame
---@field button ItemButton
---@field item BoSItem?

local function create()
  -- The button needs a global name: ContainerFrameItemButtonTemplate anchors its child
  -- textures with $parent, which only resolves for named frames.
  buttonCount = buttonCount + 1
  local name = 'BagsOfSortingItemButton' .. buttonCount

  local parent = CreateFrame('Frame', name .. 'Parent')
  parent:SetSize(SIZE, SIZE)
  -- ContainerFrameItemButtonMixin:Initialize asks its parent this; we are never a combined bag.
  parent.IsCombinedBagContainer = function() return false end

  local button = CreateFrame('ItemButton', name, parent, 'ContainerFrameItemButtonTemplate')
  button:SetAllPoints(parent)
  -- The mixin's own OnLoad already registers LeftButtonUp/RightButtonUp and LeftButton drag
  -- (Mainline/ContainerFrame.lua ContainerFrameItemButtonMixin:OnLoad); re-registering here only
  -- changes what Blizzard's handler sees.


  return { parent = parent, button = button }
end

local function reset(entry)
  entry.item = nil
  entry.button:SetID(0)
  entry.button:Hide()
  entry.parent:ClearAllPoints()
  entry.parent:SetParent(nil)
  entry.parent:Hide()
end

itemFrames.pool = pool.Named('itemButton', create, reset)

---@return BoSItemEntry
-- Ctrl+Right-click on one of our item buttons opens the item menu (manual-category membership).
-- hooksecurefunc, never HookScript on the button: HookScript wraps the button's OnClick script
-- (it re-sets the script via SetScript), which puts our closure between the click and Blizzard's
-- UseContainerItem call and draws ADDON_ACTION_FORBIDDEN on our addon. hooksecurefunc lets
-- Blizzard's handler run first with a clean stack and runs our code after it — the same observe,
-- never-replace pattern interactions.lua uses for OpenAllBags / ToggleAllBags / CloseAllBags.
-- shortcut: we match our buttons by the wrapper frame's _entry, set in Paint; Blizzard's own
-- buttons carry no such field, so their clicks pass through untouched.
if type(ContainerFrameItemButton_OnClick) == 'function' then
  hooksecurefunc('ContainerFrameItemButton_OnClick', function(self, button)
    -- Ctrl+Right is the modifier the client's item handlers leave free (wow-forever-api).
    if button == 'RightButton' and IsControlKeyDown() then
      local entry = self:GetParent()._entry
      if entry and entry.item then
        ShowItemMenu(self, entry.item)
      end
    end
  end)
end

function itemFrames.Acquire()
  return itemFrames.pool:Acquire()
end

---@param entry BoSItemEntry
function itemFrames.Release(entry)
  itemFrames.pool:Release(entry)
end

--- Point the button at the real slot, then paint from our record rather than from the
--- client's item cache, so an item whose tier-3 data has not arrived still shows its icon
--- (FR-103: uncached item data is a normal state, not an error).
---
--- bagID travels as the wrapper frame's ID, not as the `bagid` attribute:
--- GetBagID() reads self.bagID first, and a pooled button reused across bags would then
--- answer with whichever bag it last held. The parent's ID is always the one we just set.
---@param entry BoSItemEntry
---@param item BoSItem
---@param parent Frame
function itemFrames.Paint(entry, item, parent)
  entry.item = item

  entry.parent:SetParent(parent)
  entry.parent:SetFrameLevel(parent:GetFrameLevel() + 1)
  -- Both halves move (issue #34): the button carries `frameLevel="10"` from
  -- ContainerFrameItemButtonTemplate, which sits below our window's base level, so left alone the icon
  -- would draw behind the panel background.
  entry.button:SetFrameLevel(entry.parent:GetFrameLevel() + 1)
  entry.parent:SetID(item.bagID)
  -- Initialize (allowed in combat) instead of SetItemLocation (blocked in combat). Forever's
  -- signature is (containerFrame, bag, slot) — three arguments, and it is the wrapper frame that
  -- answers IsCombinedBagContainer when the button draws an empty slot's background.
  -- [in-game 2026-11-09, build 1.60.1] Passing Retail's 2 arguments shifts every one: the bagID
  -- lands in containerFrame, the slot in bag, and slot arrives nil, which is what
  -- `bad argument #1 to 'SetID'` at ContainerFrame.lua:1861 reported. BetterBags reaches the same
  -- conclusion on the same build (frames/item.lua:1393 initializeSlotButton).
  entry.button:Initialize(entry.parent, item.bagID, item.slot)
  entry.button:SetID(item.slot)
  -- Store reference for the Ctrl+Right-click handler
  entry.parent._entry = entry

  SetItemButtonTexture(entry.button, entry.item.icon or 0)
  SetItemButtonQuality(entry.button, item.quality, item.link, false, item.isBound)
  -- Issue #59: a merged cell shows the total of the piles behind it (`stackedCount`); a cell that came
  -- straight from one slot shows that slot's own count.
  local shown = item.stackedCount or item.stackCount
  SetItemButtonCount(entry.button, shown > 1 and shown or nil)
  -- The new-item glow (FR-47, issue #35), drawn by the client's own method: UpdateNewItem reads
  -- C_NewItems.IsNewItem(bagID, slot), sets NewItemTexture's atlas from the quality and plays
  -- newitemglowAnim — alpha 1 → 0.2 → 1, 0.5 s each way, looping, which is the pulsating highlight
  -- in docs/reference/new-item-highlight-*.png. When the slot is not new it hides the texture and
  -- stops the anims. Asking every paint is what makes the state ours: a pooled button never carries
  -- the glow of the item it held last refresh, and a slot the player hovered stays dark because
  -- ContainerFrameItemButton_OnEnter already removed it from the client's list. Re-derived on our
  -- refresh only: a client-side expiry that fires no BAG_UPDATE leaves the glow until the next paint,
  -- and BAG_NEW_ITEMS_UPDATED is the event to key a refresh on if that ever matters.
  entry.button:UpdateNewItem(item.quality)
  -- The ! and quest border (FR-45): Blizzard draws them in UpdateContainerButtonInfo via
  -- UpdateQuestItem(isQuestItem, questID, isActive), reading C_Container.GetContainerItemQuestInfo
  -- for the slot. Our pooled buttons never run UpdateContainerButtonInfo, so we ask the client for
  -- the same info and draw it ourselves — a quest starter the player hasn't begun gets the !,
  -- an active quest item gets the border. Same read the harvest already does (harvest.lua).
  local questInfo = C_Container.GetContainerItemQuestInfo(item.bagID, item.slot)
  entry.button:UpdateQuestItem(
    questInfo and questInfo.isQuestItem,
    questInfo and questInfo.questID,
    questInfo and questInfo.isActive)
  -- shortcut: the remaining overlays Blizzard runs in UpdateContainerButtonInfo — UpdateJunkItem,
  -- UpdateItemContextMatching, UpdateCooldown, SetReadable — arrive with the milestone that owns
  -- each one (FR-65 junk).

  -- Dim non-matching search results like Blizzard's own UI instead of hiding them.
  entry.parent:SetAlpha(search.Matches(item) and 1 or SEARCH_DIM_ALPHA)
  entry.parent:Show()
  entry.button:Show()
  -- Blizzard's own quest overlay: fills IconQuestTexture (the "!") when the slot's item starts a quest.
  -- Forever signature: UpdateQuestItem(isQuestItem, questID, isActive). Pass our harvest fields;
  -- isActive (nil) means the quest is not active, so a truthy questID draws the bang.
  entry.button:UpdateQuestItem(item.isQuestItem, item.questID)
end

--- The free-slot indicator (issue #36): the same pooled button, drawn as an empty slot with the
--- number of free slots in it. `SetItemButtonTexture(button, nil)` is what produces the client's
--- own empty-slot look — `ContainerFrameItemButtonTemplate` carries `emptyBackgroundAtlas =
--- "bags-item-slot64"` and `ItemButtonMixin:GetItemButtonBackgroundTexture` falls back to it when
--- there is no icon. `minDisplayCount` goes below Blizzard's threshold of 1 so a single free slot
--- still reads "1".
---@param entry BoSItemEntry
---@param slot BoSFreeSlot
---@param count number
---@param parent Frame
function itemFrames.PaintEmpty(entry, slot, count, parent)
  entry.item = nil

  entry.parent:SetParent(parent)
  entry.parent:SetFrameLevel(parent:GetFrameLevel() + 1)
  entry.button:SetFrameLevel(entry.parent:GetFrameLevel() + 1)
  entry.parent:SetID(slot.bagID)
  -- Initialize takes (containerFrame, bag, slot) on Forever (see itemFrames.Paint).
  entry.button:Initialize(entry.parent, slot.bagID, slot.slot)

  SetItemButtonTexture(entry.button, nil)
  SetItemButtonQuality(entry.button, nil)
  entry.button:SetHasItem(false)
  entry.button.minDisplayCount = 0
  SetItemButtonCount(entry.button, count)
  -- An empty slot is never new — and this is also what drops the glow a pooled button carried from
  -- the item it held before (issue #35).
  entry.button:UpdateNewItem(nil)

  entry.parent:Show()
  entry.button:Show()
end

--- Pre-warm the pool so a combat loot event does not have to create a secure button
--- (agents.md hard rule 3). Called once at login from the harvested item count.
---@param count number
function itemFrames.Warm(count)
  local held = {}
  for i = 1, count do
    held[i] = itemFrames.Acquire()
  end
  for i = count, 1, -1 do
    itemFrames.Release(held[i])
  end
end

-- Enabled manual categories, sorted (issue #71). Mirrors getCategoryList in editmodals.lua but
-- restricted to kind == 'manual', since rule-based categories are not editable here.
local function manualCategories()
  local cats = db.Categories()
  local out = {}
  for name, cat in pairs(cats) do
    if cat.kind == 'manual' and cat.enabled ~= false then
      out[#out + 1] = name
    end
  end
  table.sort(out)
  return out
end

-- Show item menu on Ctrl+Right-click
function ShowItemMenu(anchorFrame, item)
  local cats = db.Categories()
  local itemID = item.itemID

  -- Add to Category: every enabled manual category that does not already own the item
  local addSub = {}
  for _, name in ipairs(manualCategories()) do
    local cat = cats[name]
    if not cat.itemIDs or not cat.itemIDs[itemID] then
      addSub[#addSub + 1] = {
        text = name,
        notCheckable = true,
        func = function()
          db.AddItemToCategory(name, itemID)
          db.NotifyModelChanged()
          pipeline.Refresh('add-to-category')
          dropdown.Close()
        end,
      }
    end
  end

  -- Remove from Category: every category that owns the item's ID
  local remSub = {}
  for name, cat in pairs(cats) do
    if cat.itemIDs and cat.itemIDs[itemID] then
      remSub[#remSub + 1] = {
        text = name,
        notCheckable = true,
        func = function()
          db.RemoveItemFromCategory(name, itemID)
          db.NotifyModelChanged()
          pipeline.Refresh('remove-from-category')
          dropdown.Close()
        end,
      }
    end
  end

  local entries = {
    {
      text = item.link or ('Item ' .. item.itemID),
      isTitle = true,
      notCheckable = true,
    },
    { text = ' ', isTitle = true, notCheckable = true },
    {
      text = 'Category: ' .. (item.category or 'Unknown'),
      notCheckable = true,
      disabled = true,
    },
    {
      text = 'Bag: ' .. item.bagID .. ', Slot: ' .. item.slot,
      notCheckable = true,
      disabled = true,
    },
    { text = ' ', isTitle = true, notCheckable = true },
    -- Placeholder entries for future functionality
    {
      text = 'Move to section…',
      value = 'move_section',
      notCheckable = true,
      disabled = true,  -- TODO: implement
    },
    {
      text = 'Ignore this item',
      value = 'ignore_item',
      notCheckable = true,
      disabled = true,  -- TODO: implement
    },
    {
      text = 'Clear ignore',
      value = 'clear_ignore',
      notCheckable = true,
      disabled = true,  -- TODO: implement
    },
    { text = ' ', isTitle = true, notCheckable = true },
    -- Issue #71: edit this item's manual-category membership
    {
      text = 'Add to Category',
      notCheckable = true,
      hasArrow = true,
      menuList = addSub,
    },
    {
      text = 'Remove from Category',
      notCheckable = true,
      hasArrow = true,
      menuList = remSub,
    },
    {
      text = 'Exclude from category',
      notCheckable = true,
      disabled = true,
    },
  }
  dropdown.Show(anchorFrame, entries)
end

return itemFrames
