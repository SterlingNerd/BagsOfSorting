-- Section blocks: a title plus the grid of item buttons its categories produced (FR-11).
-- Sections are pooled too, so a 20-section window does not allocate 20 frames per refresh.

local _, addon = ...

---@class SectionFrames: BoSModule
local sectionFrames = addon:NewModule('SectionFrames')

local constants = addon:GetModule('Constants')
local pool = addon:GetModule('Pool')
local itemFrames = addon:GetModule('ItemFrames')
local dropdown = addon:GetModule('Dropdown')
local pipeline = addon:GetModule('Pipeline')
local db = addon:GetModule('DB')
local editModals = addon:GetModule('EditModals')
local search = addon:GetModule('Search')

-- Blizzard dims non-matching search results instead of hiding them.
local SEARCH_DIM_ALPHA = 0.35

local CELL = constants.BUTTON_SIZE + constants.BUTTON_GAP

-- True when two records point at the same physical slot: same bag, same slot,
-- same item id. A button already showing that slot in the same cell can be
-- left untouched across a refresh: re-anchoring, Hide or Initialize mid
-- right-click cancels the click, because Blizzard runs UseContainerItem on
-- RightButtonUp and the button must still exist under the cursor to receive it.
local function sameItemSlot(a, b)
  return a and b and a.bagID == b.bagID and a.slot == b.slot and a.itemID == b.itemID
end

-- Refresh a button's display without touching its visibility, parent, anchor
-- or slot id: texture, count, quality and new-item glow are all input-safe.
local function refreshItemDisplay(entry, item)
  entry.item = item
  local shown = item.stackedCount or item.stackCount
  SetItemButtonTexture(entry.button, item.icon or 0)
  SetItemButtonQuality(entry.button, item.quality, item.link, false, item.isBound)
  SetItemButtonCount(entry.button, shown > 1 and shown or nil)
  entry.button:UpdateNewItem(item.quality)
  entry.parent:SetAlpha(search.Matches(item) and 1 or SEARCH_DIM_ALPHA)
end

---@class BoSSectionFrame
---@field frame Frame
---@field title FontString
---@field items BoSItemEntry[]
---@field empty BoSItemEntry?  -- the section's own free-slot cell (issue #44)

local function create()
  local frame = CreateFrame('Frame')
  -- Lua-created frames take mouse input by default, and a section covers the whole window body:
  -- left as-is it swallows every press, so the window could not be dragged at all. The item
  -- buttons are children and keep their own input.
  frame:EnableMouse(false)
  frame:SetFrameLevel(1)
  local title = frame:CreateFontString(nil, 'OVERLAY', 'GameFontNormal')
  title:SetPoint('TOPLEFT', 0, 0)
  title:SetJustifyH('LEFT')
  title:SetWordWrap(true)
  -- Transparent button over the title area to catch right-clicks (FontStrings can't receive mouse events)
  local titleButton = CreateFrame('Button', nil, frame)
  titleButton:SetPoint('TOPLEFT', 0, 0)
  titleButton:SetSize(1, constants.SECTION_TITLE_HEIGHT) -- height fixed, width set in Render
  titleButton:EnableMouse(true)
  titleButton:SetFrameLevel(frame:GetFrameLevel() + 2)
  titleButton:SetScript('OnMouseDown', function(self, button)
    if button == 'RightButton' then
      local sectionFrame = self:GetParent()
      local sectionModel = sectionFrame._model
      local windowConfig = sectionFrame._windowConfig
      if sectionModel and windowConfig then
        ShowSectionMenu(self, sectionModel, windowConfig)
      end
    end
  end)
  return { frame = frame, title = title, titleButton = titleButton, items = {} }
end

local function clearItems(section)
  for i = #section.items, 1, -1 do
    itemFrames.Release(section.items[i])
    section.items[i] = nil
  end
  if section.empty then
    itemFrames.Release(section.empty)
    section.empty = nil
    section.frame.EmptySlot = nil
  end
end

local function reset(section)
  clearItems(section)
  section.frame:ClearAllPoints()
  section.frame:SetParent(nil)
  section.frame:Hide()
end

sectionFrames.pool = pool.Named('section', create, reset)

--- Release the buttons a section no longer needs, keeping the frame itself.
---@param section BoSSectionFrame
function sectionFrames.ClearItems(section)
  clearItems(section)
end

---@return BoSSectionFrame
function sectionFrames.Acquire()
  return sectionFrames.pool:Acquire()
end

---@param section BoSSectionFrame
function sectionFrames.Release(section)
  sectionFrames.pool:Release(section)
end

---@param section BoSSectionFrame
---@param model BoSSectionModel
---@param parent Frame
---@param offsetY number distance down from the window's content top
---@param windowConfig any
function sectionFrames.Render(section, model, parent, offsetY, windowConfig)
  -- Guard: offsetY can be nil if flow.Layout hasn't run or section was added late
  offsetY = offsetY or 0
  -- Defensive defaults if flow.Layout didn't set them (e.g. section added after layout)
  model.width = model.width or (windowConfig.columns or 5) * (constants.BUTTON_SIZE + constants.BUTTON_GAP)
  model.height = model.height or constants.SECTION_TITLE_HEIGHT
  model.cols = model.cols or (windowConfig.columns or 5)
  model.rows = model.rows or 0

  -- Store references for the right-click handler
  section.frame._model = model
  section.frame._windowConfig = windowConfig

  section.frame:SetParent(parent)
  section.frame:SetFrameLevel(parent:GetFrameLevel() + 1)
  section.frame:ClearAllPoints()
  section.frame:SetPoint('TOPLEFT', parent, 'TOPLEFT',
    constants.WINDOW_PADDING, -(constants.WINDOW_TITLE_HEIGHT + offsetY))
  section.frame:SetSize(model.width, model.height)
  section.frame:Show()

  section.title:SetText(model.name)
  section.title:SetWidth(model.width)
  section.titleButton:SetWidth(model.width)

  -- Collapsed section: only show header, no items
  if model.collapsed then
    section.frame:SetHeight(constants.SECTION_TITLE_HEIGHT)
    clearItems(section)
    return section
  end

  local items = model.items
  local old = section.items
  section.items = {}

  for i, item in ipairs(items) do
    local entry = old[i]
    if entry and sameItemSlot(entry.item, item) then
      -- Same slot in the same cell: leave the button exactly as it is so an
      -- in-progress right-click is not cancelled by a mid-click Hide,
      -- Initialize or re-anchor.
      section.items[i] = entry
      refreshItemDisplay(entry, item)
    else
      if entry then itemFrames.Release(entry) end
      entry = itemFrames.Acquire()
      itemFrames.Paint(entry, item, section.frame)
      section.items[i] = entry
      local col = (i - 1) % model.cols
      local row = math.floor((i - 1) / model.cols)
      entry.parent:ClearAllPoints()
      entry.parent:SetPoint('TOPLEFT', section.frame, 'TOPLEFT', col * CELL, -(constants.SECTION_TITLE_HEIGHT + row * CELL))
    end
  end

  -- Release leftover old entries that no longer have a cell.
  for i = #items + 1, #old do
    itemFrames.Release(old[i])
  end

  -- The section's own free-slot cell (issue #44): the same empty slot the window-level indicator
  -- draws (#36), placed after this block's last row and pointing at a real free slot in the bag
  -- this section's category pairs with. It sits on the section frame the way the window's indicator
  -- sits on the window shell, so /bos test reads the drawn state, not the model's claim about it.
  if model.emptyOffsetY then
    if not section.empty then
      section.empty = itemFrames.Acquire()
    end
    itemFrames.PaintEmpty(section.empty, model.emptySlot, model.emptySlots, section.frame)
    section.empty.parent:ClearAllPoints()
    section.empty.parent:SetPoint('TOPLEFT', section.frame, 'TOPLEFT', 0, -model.emptyOffsetY)
    section.frame.EmptySlot = section.empty.button
  elseif section.empty then
    itemFrames.Release(section.empty)
    section.empty = nil
    section.frame.EmptySlot = nil
  end

  return section
end

-- Find the section config this menu was opened for, so priority edits write back to the right row.
local function sectionConfigFor(windowConfig, sectionId)
  for _, sectionConfig in ipairs(windowConfig.sections or {}) do
    if sectionConfig.id == sectionId then return sectionConfig end
  end
end

-- Move a section one step up or down within windowConfig.sections (array order == display order).
-- Swaps adjacent entries so the window repaints in the new order on the next refresh.
local function moveSection(direction, sectionConfig, windowConfig)
  local sections = windowConfig.sections or {}
  local idx
  for i, s in ipairs(sections) do
    if s.id == sectionConfig.id then idx = i; break end
  end
  if not idx then return end
  local target = (direction == 'up') and (idx - 1) or (idx + 1)
  if target < 1 or target > #sections then return end
  sections[idx], sections[target] = sections[target], sections[idx]
  db.NotifyModelChanged()
  pipeline.Refresh('section-move')
end

-- Build the priority submenu entries (-5 … +5, default 0).
local function priorityEntries(sectionConfig)
  local out = {}
  for v = -5, 5 do
    local val = v -- capture per iteration so each entry keeps its own value
    out[#out + 1] = {
      text = tostring(val),
      value = val,
      checked = function() return (sectionConfig and sectionConfig.priority or 0) == val end,
      func = function()
        if sectionConfig then
          sectionConfig.priority = val
          db.NotifyModelChanged()
          pipeline.Refresh('section-priority')
        end
        if CloseDropDownMenus then CloseDropDownMenus() end
      end,
      notCheckable = true,
    }
  end
  return out
end

-- Show the section header context menu
function ShowSectionMenu(anchorFrame, model, windowConfig)
  local isCollapsed = model.collapsed or false
  local sectionConfig = sectionConfigFor(windowConfig, model.id)
  local sectionIdx, sectionCount = 0, #(windowConfig.sections or {})
  for i, s in ipairs(windowConfig.sections or {}) do
    if s.id == model.id then sectionIdx = i; break end
  end
  local entries = {
    {
      text = isCollapsed and 'Uncompress' or 'Compress',
      value = 'toggle_collapse',
      func = function()
        -- Find the section config in the window and toggle collapsed
        for _, cfg in ipairs(windowConfig.sections or {}) do
          if cfg.id == model.id then
            cfg.collapsed = not isCollapsed
            break
          end
        end
        db.NotifyModelChanged()
        pipeline.Refresh('section-toggle')
      end,
      notCheckable = true,
    },
    { text = ' ', isTitle = true, notCheckable = true },
    {
      text = 'Edit Section…',
      value = 'edit_section',
      func = function()
        OpenSectionEditModal(model, windowConfig)
      end,
      notCheckable = true,
    },
    {
      text = 'Add Section Below',
      value = 'add_section',
      func = function()
        AddSectionBelow(model, windowConfig)
      end,
      notCheckable = true,
    },
    {
      text = 'Move Up',
      value = 'move_up',
      disabled = (sectionIdx <= 1),
      func = function()
        moveSection('up', sectionConfig, windowConfig)
        if CloseDropDownMenus then CloseDropDownMenus() end
      end,
      notCheckable = true,
    },
    {
      text = 'Move Down',
      value = 'move_down',
      disabled = (sectionIdx >= sectionCount),
      func = function()
        moveSection('down', sectionConfig, windowConfig)
        if CloseDropDownMenus then CloseDropDownMenus() end
      end,
      notCheckable = true,
    },
    {
      text = 'Priority',
      value = 'priority',
      func = function()
        -- EasyMenu is not on this client, so hasArrow/menuList submenus repeat the
        -- top-level menu instead of nesting. Close this menu and open a fresh one
        -- with just the -5 … +5 range (dropdown.Show handles closing on click).
        dropdown.Close()
        dropdown.Show(anchorFrame, priorityEntries(sectionConfig))
      end,
      notCheckable = true,
    },
  }
  dropdown.Show(anchorFrame, entries)
end

-- Open edit modal for section
function OpenSectionEditModal(model, windowConfig)
  editModals.OpenSectionEdit(model, windowConfig)
end

-- Add a new section below the current one, then open its editor: the section is an unbound
-- placeholder (hidden until it holds items), so adding it opens the editor to bind it (#105).
function AddSectionBelow(model, windowConfig)
  local newSection = editModals.AddSectionBelow(model, windowConfig)
  OpenSectionEditModal(newSection, windowConfig)
end

return sectionFrames
