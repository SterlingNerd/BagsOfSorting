-- The phase runner (docs/03 §The pipeline). Phases 1-7 are pure over data and never touch a
-- frame; the finished model is published as an event and frames/window renders it (NFR-4).

local _, addon = ...

---@class Pipeline: BoSModule
local pipeline = addon:NewModule('Pipeline')

local constants = addon:GetModule('Constants')
local context = addon:GetModule('Context')
local async = addon:GetModule('Async')
local events = addon:GetModule('Events')
local db = addon:GetModule('DB')
local harvest = addon:GetModule('Harvest')
local enrich = addon:GetModule('Enrich')
local classify = addon:GetModule('Classify')
local sortmod = addon:GetModule('Sort')
local log = addon:GetModule('Log')

---@type BoSWindowModel[]
local model
---@type table<string, boolean>
local visible
---@type BoSContext?
local last

--- Resolves section category bindings into include and exclude sets (FR-11b, FR-11c).
--- A trailing `*` or `.` binds the whole dotted group: a prefix match over category names,
--- resolved at classify time, so adding a child category needs no re-binding.
--- A `!` prefix excludes that binding from the section; excludes subtract from includes.
---@param bindings string[]?
---@return string[] includes  -- resolved include category names, sorted and deduped
---@return string[] excludes  -- resolved exclude category names, sorted and deduped
function pipeline.ResolveBindings(bindings)
  local categories = db.Categories()
  local includes, excludes = {}, {}
  local seenInc, seenExc = {}, {}

  local function add(list, seen, name)
    if not seen[name] then
      if not categories[name] then
        log.Debug('section binds unknown category', name)
      else
        seen[name] = true
        list[#list + 1] = name
      end
    end
  end

  for _, binding in ipairs(bindings or {}) do
    local exclude = binding:sub(1, 1) == '!'
    local pat = binding:sub(exclude and 2 or 1)
    local list, seen = exclude and excludes or includes, exclude and seenExc or seenInc
    if pat == '' then
      log.Debug('section has empty binding', binding)
    elseif pat:sub(-1) == '*' or pat:sub(-1) == '.' then
      local prefix = pat:sub(1, -2):lower()
      for name in pairs(categories) do
        if name:lower():sub(1, #prefix) == prefix then add(list, seen, name) end
      end
    else
      add(list, seen, pat)
    end
  end

  table.sort(includes)
  table.sort(excludes)
  return includes, excludes
end

--- The free-slot count a section claims from the specialty bags its categories pair with
--- (issue #44). Two categories on one family count that bag once, and a family with no bag
--- equipped counts nothing — the AC's "hidden when no corresponding tradeskill bag is equipped".
--- A disabled category contributes nothing here either, exactly as it owns no items.
---@param names string[]
---@param side string  -- which half of the character the window draws: 'backpack' | 'bank'
---@return number free
---@return BoSFreeSlot? slot
local function sectionFreeSlots(names, side)
  local categories, seen = db.Categories(), {}
  local total, first = 0, nil
  for _, name in ipairs(names) do
    local category = categories[name]
    local family = category and category.enabled ~= false and category.bagFamily
    if family and not seen[family] then
      seen[family] = true
      total = total + harvest.FreeSlotsForFamily(family, side)
      first = first or harvest.FirstFreeSlotForFamily(family, side)
    end
  end
  return total, first
end

--- Last section of the given window kind (backpack/bank), preferring the window named
--- `name`. Used as the safety-valve home for unmatched items when Unmatched Items is bound
--- to no section on that side, so those items still appear somewhere instead of vanishing.
local function lastSectionOfKind(models, kind, name)
  local byName, any = nil, nil
  for _, window in ipairs(models) do
    if window.kind == kind then
      local sections = window.sections
      if #sections > 0 then any = sections[#sections] end
      if window.name == name then byName = sections[#sections] end
    end
  end
  return byName or any
end

--- Last section of the backpack window in saved (display) order.
local function lastBackpackSection(models)
  return lastSectionOfKind(models, 'backpack', 'Backpack')
end

--- Last section of the bank window in saved (display) order.
local function lastBankSection(models)
  return lastSectionOfKind(models, 'bank', 'Bank')
end

--- The fallback home for unmatched backpack items: the last section of the Backpack
--- window, created on demand when that window has no sections at all so unmatched
--- items still appear instead of vanishing. We do not touch db.Windows(); this section
--- lives only in the built model.
local function backpackFallbackSection(models)
  local window = nil
  for _, w in ipairs(models) do
    if w.kind == 'backpack' and w.name == 'Backpack' then window = w break end
  end
  if not window then return nil end
  local sections = window.sections
  if #sections > 0 then return sections[#sections] end
  local section = { id = 's_safety_valve', name = 'Unmatched Items', categories = {}, excludes = {}, items = {}, itemIDSet = {}, collapsed = false, priority = 0 }
  window.sections[#window.sections + 1] = section
  return section
end

--- Phase 4: category -> section -> window, applying the duplicate policy (FR-15).
--- An item is drawn once unless its owning category opted into duplication.
---@param placements table<string, BoSItem[]>
---@param items BoSItem[]? The harvested records classify placed. The direct-item path must mark
---these same records in placedByNonDuplicate — a fresh harvest.Items() call rebuilds the records,
---and the phase-B catch-all would then draw a bound item a second time (issue #105).
---@return BoSWindowModel[] models
---@return table<string, boolean> visible
function pipeline.Assign(placements, items)
  -- Issue #33 / FR-50: search dims non-matches instead of hiding them (Blizzard's own UI does the
  -- same: every item stays placed, non-matches just go dim). classify already ran over every item;
  -- placements pass through untouched so the grid stays compact and no item vanishes.
  local models = {}
  local shown = {}
  local placedByNonDuplicate = {}
  local counted = {}
  -- Every section across every window, ranked so item claiming is decided by section
  -- priority (higher wins), ties broken by saved array order. Sections keep their saved
  -- (display) order inside each window.
  local allSections = {}

  for _, config in ipairs(db.Windows()) do
    -- config.hidden is the window's own X: closed windows are not in the model at all, which
    -- is what keeps windows.Prune from reopening them on the next refresh.
    -- A bank window is in the model only while the bank is open (issue #47, AC-13): the harvest
    -- drops containers 6..14 on BANKFRAME_CLOSED, so past that a bank window is a frame around
    -- nothing.
    local isBank = config.kind == 'bank'
    if not config.hidden and (not isBank or harvest.BankOpen()) then
      local window = {
        id = config.id,
        name = config.name,
        kind = config.kind,
        columns = config.columns or 5,
        scale = config.scale or 1,
        config = config,
        sections = {},
        -- Issue #33: only the default backpack window draws the search box; every other window
        -- is a plain view over the same inventory with no duplicated search bar.
        showSearch = config.kind == 'backpack' and config.name == 'Backpack',
      }

      -- Equipment windows (w11 backpack, w12 bank): one section per equipment set, always
      -- (issue #57), plus any custom section the player saved on the window (issue #104).
      -- Per-set sections live only in this pass; writing them back would overwrite the profile's
      -- own saved section list. Custom sections claim through the normal category/direct-item
      -- path, not the equipment-set path.
      local isEquipmentWindow = config.id == 'w11' or config.id == 'w12'
      local sectionConfigs = config.sections or {}
      if isEquipmentWindow then
        local cats = db.Categories()
        local equipmentCats = {}
        for name, cat in pairs(cats) do
          if name:match('^Equipment%.') then
            equipmentCats[#equipmentCats + 1] = { name = name, cat = cat }
          end
        end
        table.sort(equipmentCats, function(a, b) return a.name < b.name end)

        -- A saved section's `!` excludes name real categories; those sets drop out of the
        -- per-set expansion instead of being silently ignored.
        local excludedSets = {}
        for _, sc in ipairs(sectionConfigs) do
          for _, binding in ipairs(sc.categories or {}) do
            if binding:sub(1, 1) == '!' and cats[binding:sub(2)] then
              excludedSets[binding:sub(2)] = true
            end
          end
        end

        -- Saved per-set sections keyed by the Equipment.* category they bind, so a player's
        -- saved priority/collapsed on a per-set section survives the expansion.
        local savedByCat = {}
        for _, sc in ipairs(sectionConfigs) do
          for _, binding in ipairs(sc.categories or {}) do
            local pat = binding:sub(1, 1) == '!' and binding:sub(2) or binding
            if cats[pat] and pat:match('^Equipment%.') then
              savedByCat[pat] = sc
            end
          end
        end

        local expanded = {}
        for _, ec in ipairs(equipmentCats) do
          if not excludedSets[ec.name] then
            local setName = ec.name:match('^Equipment%.(.+)$') or ec.name
            local saved = savedByCat[ec.name]
            expanded[#expanded + 1] = {
              id = 's_eq_' .. ec.name:gsub('[^%w]', '_'),
              name = setName,
              categories = { ec.name },
              collapsed = saved and saved.collapsed or false,
              priority = saved and saved.priority or 0,
              -- Issue #104 user ask: gear-set sections may draw an item another section
              -- already placed (intentional duplication for gear sets); other sections
              -- must not.
              duplicate = true,
              _equipmentWindow = true,
            }
          end
        end
        -- A saved section whose bindings the per-set expansion does not already cover survives as
        -- its own section (issue #104). Bindings to an existing Equipment.* category, and the
        -- Equipment group wildcards, are covered by the expansion above; anything else — a custom
        -- category, another wildcard, a direct item ID — becomes a custom section.
        for _, sc in ipairs(sectionConfigs) do
          local custom = {}
          for _, binding in ipairs(sc.categories or {}) do
            local pat = binding:sub(1, 1) == '!' and binding:sub(2) or binding
            local wildcard = pat:sub(-1) == '*' or pat:sub(-1) == '.'
            local covered = (wildcard and pat:sub(1, -2) == 'Equipment')
              or (cats[pat] ~= nil and pat:match('^Equipment%.') ~= nil)
            if not covered and binding:sub(1, 1) ~= '!' then
              custom[#custom + 1] = binding
            end
          end
          -- An unbound saved section survives as a placeholder (issue #105): creation makes one,
          -- and it must stay in the window until it is bound.
          local placeholder = not next(sc.categories or {}) and not (sc.items and #sc.items > 0)
          if #custom > 0 or (sc.items and #sc.items > 0) or placeholder then
            expanded[#expanded + 1] = {
              id = sc.id, name = sc.name,
              categories = custom, items = sc.items,
              collapsed = sc.collapsed, duplicate = sc.duplicate, priority = sc.priority,
              _equipmentWindow = false,
            }
          end
        end
        sectionConfigs = expanded
      end

      -- For equipment windows: pre-collect equipment items so they appear in all matching sets
      local equipmentItemSets = {}
      if isEquipmentWindow then
        local cats = db.Categories()
        for catName, cat in pairs(cats) do
          if catName:match('^Equipment%.') and cat.itemIDs then
            for _, item in ipairs(harvest.Items()) do
              if (item.containerKind == 'bank') == isBank
                and cat.itemIDs[item.itemID] then
                local sets = equipmentItemSets[item]
                if not sets then sets = {} equipmentItemSets[item] = sets end
                sets[#sets + 1] = catName
              end
            end
          end
        end
      end

      -- Build every section skeleton in saved array order (its display order) and collect
      -- all sections across windows so item claiming is ranked by section priority.
      local sectionOrder = 0
      for _, sectionConfig in ipairs(sectionConfigs) do
        if not sectionConfig.hidden then
          sectionOrder = sectionOrder + 1
          local includes, excludes = pipeline.ResolveBindings(sectionConfig.categories)
          local excludesSet = {}
          for _, name in ipairs(excludes) do excludesSet[name] = true end
          local effective = {}
          for _, name in ipairs(includes) do
            if not excludesSet[name] then effective[#effective + 1] = name end
          end
          local itemIDSet = {}
          for _, id in ipairs(sectionConfig.items or {}) do itemIDSet[id] = true end
          -- A section with no bindings at all is a creation placeholder (issue #105): show it as an
          -- empty header until bound. Bindings that merely resolve to empty (a wildcard with no
          -- live categories) are not placeholders — #57 hides those.
          local placeholder = not next(sectionConfig.categories or {}) and not (sectionConfig.items and #sectionConfig.items > 0)
          local section = { id = sectionConfig.id, name = sectionConfig.name, categories = includes, excludes = excludes, items = {}, itemIDSet = itemIDSet, collapsed = sectionConfig.collapsed or false, priority = sectionConfig.priority or 0, duplicate = sectionConfig.duplicate }
          window.sections[#window.sections + 1] = section
          allSections[#allSections + 1] = {
            -- Custom sections in an equipment window claim via the normal category/direct-item path
            -- (issue #104); per-set sections keep the equipment-set path.
            section = section, names = effective, excludes = excludesSet, isBank = isBank,
            isEquipmentWindow = isEquipmentWindow and (sectionConfig._equipmentWindow ~= false),
            equipmentItemSets = equipmentItemSets,
            priority = section.priority,
            windowOrder = #models,
            sectionIndex = sectionOrder,
            placeholder = placeholder,
          }
        end
      end

      local side = isBank and 'bank' or 'backpack'
      if not counted[side] then
        counted[side] = true
        if not isBank then window.showMoney = true end
        local free = harvest.FreeSlots(side)
        if free > 0 then window.emptySlots = free; window.emptySlot = harvest.FirstFreeSlot(side) end
      end

      models[#models + 1] = window
      shown[config.id] = true
    end
  end

  -- Phase A: claim items from specific (non-Unmatched Items) category placements.
  -- Sections ranked by section priority (higher wins), ties broken by saved array order
  -- (window order, then section index). Unmatched Items is excluded: it is the fallback for
  -- items that match no specific category, handled in phase B.
  table.sort(allSections, function(a, b)
    if a.priority ~= b.priority then return a.priority > b.priority end
    if a.windowOrder ~= b.windowOrder then return a.windowOrder < b.windowOrder end
    return a.sectionIndex < b.sectionIndex
  end)
  for _, entry in ipairs(allSections) do
    local section = entry.section
    if entry.isEquipmentWindow then
      -- Claim items whose equipment set is one this section binds.
      -- Respects duplicate like the non-equipment path: a duplicate section may claim an
      -- item another section already placed (intentional duplication for gear sets); a
      -- non-duplicate section never claims an item already placed.
      for item, sets in pairs(entry.equipmentItemSets) do
        local bound = false
        for _, s in ipairs(sets) do
          for _, cn in ipairs(entry.names) do
            if s == cn then bound = true break end
          end
          if bound then break end
        end
        if bound then
          if not placedByNonDuplicate[item] or entry.section.duplicate then
            section.items[#section.items + 1] = item
            if not entry.section.duplicate then
              placedByNonDuplicate[item] = true
            end
          end
        end
      end
    else
      -- Item-level exclusion: an item that matches any excluded category is kept out of
      -- this section even if it also matches an included category. `!Equipment.*` keeps
      -- Equipment items out of an `Armor`-bound section, for example.
      local excludedItems = {}
      if entry.excludes then
        for excludedCat in pairs(entry.excludes) do
          for _, item in ipairs(placements[excludedCat] or {}) do
            excludedItems[item] = true
          end
        end
      end

      for _, categoryName in ipairs(entry.names) do
        if categoryName ~= 'Unmatched Items' then
          for _, item in ipairs(placements[categoryName] or {}) do
            -- Item-level exclusion: an item matching any excluded category is kept out of
            -- this section even if it also matches an included category. `!Equipment.*` keeps
            -- Equipment items out of an `Armor`-bound section; Unmatched Items may still claim it.
            if not excludedItems[item]
              and (item.containerKind == 'bank') == entry.isBank
              and (not placedByNonDuplicate[item] or entry.section.duplicate) then
              if not entry.section.duplicate then
                placedByNonDuplicate[item] = true
              end
              section.items[#section.items + 1] = item
            end
          end
        end
      end
      -- Direct item bindings: item IDs bound straight to the section, not via a category.
      if next(section.itemIDSet) then
        for _, item in ipairs(items or harvest.Items()) do
          if (item.containerKind == 'bank') == entry.isBank
            and not placedByNonDuplicate[item]
            and section.itemIDSet[item.itemID] then
            section.items[#section.items + 1] = item
            placedByNonDuplicate[item] = true
          end
        end
      end
    end
  end

  -- Phase B: claim Unmatched Items items (items that matched no specific category). These go
  -- to Unmatched Items sections in saved array order (window order, then section index), never
  -- by section priority -- so a high-priority section can't sweep every unmatched item just
  -- because it also binds Unmatched Items.
  local catchallSections = {}
  for _, entry in ipairs(allSections) do
    for _, cn in ipairs(entry.names) do
      if cn == 'Unmatched Items' then
        catchallSections[#catchallSections + 1] = entry
        break
      end
    end
  end
  table.sort(catchallSections, function(a, b)
    if a.windowOrder ~= b.windowOrder then return a.windowOrder < b.windowOrder end
    return a.sectionIndex < b.sectionIndex
  end)
  for _, entry in ipairs(catchallSections) do
    local section = entry.section
    for _, item in ipairs(placements['Unmatched Items'] or {}) do
      if (item.containerKind == 'bank') == entry.isBank and not placedByNonDuplicate[item] then
        placedByNonDuplicate[item] = true
        section.items[#section.items + 1] = item
      end
    end
  end

  -- Safety valve: pretend Unmatched Items is bound so items that matched nothing still
  -- appear instead of vanishing. If no section on a side binds it, route that side's
  -- unmatched items to that side's last section. We do not add the category to any section
  -- binding list -- just act as if one section claims it.
  local function hasCatchallOnSide(entries, isBank)
    for _, entry in ipairs(entries) do
      if entry.isBank == isBank then return true end
    end
    return false
  end

  local function routeUnmatchedTo(fallback, candidates, wantBank)
    if not fallback then return end
    for _, item in ipairs(candidates) do
      if (item.containerKind == 'bank') == wantBank and not placedByNonDuplicate[item] then
        placedByNonDuplicate[item] = true
        fallback.items[#fallback.items + 1] = item
      end
    end
  end

  local unmatched = placements['Unmatched Items'] or {}

  if not hasCatchallOnSide(catchallSections, false) then
    routeUnmatchedTo(backpackFallbackSection(models), unmatched, false)
  end
  if not hasCatchallOnSide(catchallSections, true) then
    routeUnmatchedTo(lastBankSection(models), unmatched, true)
  end

  -- Issue #44: free-slot count and the show/hide decision, now that all items are placed.
  for _, entry in ipairs(allSections) do
    local section = entry.section
    local free, slot = sectionFreeSlots(entry.names, entry.isBank and 'bank' or 'backpack')
    local hasEmptyCategory = false
    for _, categoryName in ipairs(entry.names) do
      local cat = db.Categories()[categoryName]
      if cat and cat._showEmpty then hasEmptyCategory = true break end
    end
    -- An unbound section is a creation placeholder (issue #105): it draws nothing, so show it as
    -- an empty header until bound — otherwise adding a section appears to do nothing.
    local showSection
    if entry.isEquipmentWindow then
      showSection = #section.items > 0 or entry.placeholder
    else
      showSection = #section.items > 0 or entry.placeholder or free > 0 or hasEmptyCategory or db.Settings().display.showEmptySections
    end
    if not showSection then
      section._hide = true
    elseif free > 0 then
      section.emptySlots = free; section.emptySlot = slot
    end
  end

  -- Drop sections that ended up empty, keeping display (saved array) order.
  for _, window in ipairs(models) do
    local kept = {}
    for _, section in ipairs(window.sections) do
      if not section._hide then
        section._hide = nil
        kept[#kept + 1] = section
      end
    end
    window.sections = kept
  end

  return models, shown
end

--- Issue #59 (FR-43): identical stacks of one item draw as one cell carrying the true total
--- (3 × 20 → one cell, 60). This is BetterBags' virtual stacking over our own records: the group key
--- is the item's **identity** — its hyperlink, which carries the enchant, gems, suffix and bonus ids
--- — and not the bare item id, because two cloth shirts with the same id and different stats are not
--- the same item and must not hide each other (BetterBags `data/stacks.lua` groups on an item hash
--- built from those same link fields).
---
--- `stackedCount` is the total the cell shows; `stackCount` stays the count of the real slot the cell
--- points at, which is the pile a click picks up. Like BetterBags' stack root, that slot is the
--- **biggest** pile, so the click moves as much of the total as any one slot can. The record shown is
--- a copy for one reason: a section with `duplicate = true` places the same harvested item in two
--- sections at once, and summing onto the shared record would count it twice.
---
--- shortcut: one cell still points at one real slot, so a click moves that pile and not the total —
--- the same thing BetterBags does — and #60 (Blizzard's `CleanUpBags`) is what makes the physical bags
--- match the number. Groups keep the order the sort gave them; ties keep the first pile, since this
--- iteration walks a sorted array and needs no tie-break of its own. A total above 9999 draws as
--- Blizzard's own `*` (`GetFormattedItemQuantity`).
---@param items BoSItem[]
---@return BoSItem[]
local function combineStacks(items)
  local out, groups = {}, {}
  for _, item in ipairs(items) do
    local key = item.link or item.itemID
    local merged = groups[key]
    if not merged then
      local copy = {}
      for field, value in pairs(item) do copy[field] = value end
      copy.stackedCount = copy.stackCount
      groups[key] = copy
      out[#out + 1] = copy
    elseif item.stackCount > merged.stackCount then
      local total = merged.stackedCount + item.stackCount
      for field, value in pairs(item) do merged[field] = value end
      merged.stackedCount = total
    else
      merged.stackedCount = merged.stackedCount + item.stackCount
    end
  end
  return out
end

--- Phases 3-7 for an already-enriched item list.
---@param ctx BoSContext
---@param items BoSItem[]
--- Returns a predicate: true if a category consumes ownership (is bound to at least one
-- non-duplicate section). Categories bound only to duplicate sections -- or to none -- add
-- a placement without consuming it, so `Unmatched Items` can still claim the item.
local function sectionConsumesOwnership()
  local boundToSection, boundToNonDup = {}, {}
  for _, config in ipairs(db.Windows()) do
    for _, sectionConfig in ipairs(config.sections or {}) do
      if not sectionConfig.hidden then
        for _, binding in ipairs(sectionConfig.categories or {}) do
          local name = binding:sub(1, 1) == '!' and binding:sub(2) or binding
          boundToSection[name] = true
          if not sectionConfig.duplicate then boundToNonDup[name] = true end
        end
      end
    end
  end
  return function(name)
    if not boundToSection[name] then return true end
    return boundToNonDup[name] == true
  end
end

function pipeline.Finish(ctx, items)
  context.MarkPhase(ctx, 'enrich')
  local placements = classify.Run(items, db.Categories(), sectionConsumesOwnership())
  context.MarkPhase(ctx, 'classify')
  addon:GetModule('Equipment').DistributeMultiSetItems()
  local models, shown = pipeline.Assign(placements, items)
  context.MarkPhase(ctx, 'assign')
  local itemSort = db.Settings().sorting.item
  local merge = db.Settings().stacking.showStacks ~= 'always'
  for _, window in ipairs(models) do
    for _, section in ipairs(window.sections) do
      sortmod.Items(section.items, itemSort)
      if merge then section.items = combineStacks(section.items) end
    end
  end
  context.MarkPhase(ctx, 'sort')
  for _, window in ipairs(models) do addon:GetModule('Flow').Layout(window) end
  context.MarkPhase(ctx, 'flow')
  model, visible, last = models, shown, ctx
  events.Emit('BOS_REFRESH_DONE', models, shown, ctx)
end

--- Phases 1-2, then 3-7 either inline or chunked across frames (FR-100, FR-102).
---@param reason string
function pipeline.Refresh(reason)
  local ctx = context.New(reason)
  local items = harvest.Items()
  context.MarkPhase(ctx, 'harvest')
  local function enrichOne(item) enrich.Enrich(item); enrich.RequestMissing(ctx, item) end
  if #items > constants.ASYNC_ITEM_THRESHOLD then
    async.Batch(ctx, items, enrichOne)
    async.OnIdle(function() if context.IsStale(ctx) then return end; pipeline.Finish(ctx, items) end)
  else
    for i = 1, #items do enrichOne(items[i]) end
    pipeline.Finish(ctx, items)
  end
end

function pipeline.Model() return model end
function pipeline.Visible() return visible end
function pipeline.Last() return last end
return pipeline