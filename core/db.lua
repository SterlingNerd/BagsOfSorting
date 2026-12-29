-- SavedVariables + our own profile store (docs/04). No library.
--
-- Rule of the schema: config is persisted, derived state is not. Nothing derived is written
-- to SavedVariables (FR-109): no item cache, no bank snapshot, no alt snapshot.
--
-- shortcut: only the shared Default profile is read in the prototype; FR-91 per-character
-- overrides (Default + differences) arrive with the profiles UI at M5. The `profiles` table
-- shape is already the final one, so that is a reader change, not a schema change.

local _, addon = ...

---@class DB: BoSModule
local db = addon:NewModule('DB')

local log = addon:GetModule('Log')
local constants = addon:GetModule('Constants')
local client = addon:GetModule('Client')

local BAG = constants.BAG_FAMILY

db.CURRENT_VERSION = 11

---@class BoSSettings
-- Only settings something actually reads are present (FR-80: a setting with no UI home is
-- not added). The rest of docs/04 §settings arrives with the pane that edits it.
local DEFAULT_SETTINGS = {
  sorting = {
    item = 'nameThenQuality',   -- FR-46: nameThenQuality | qualityThenName | ilvl | expansion
    sortBankWithBackpack = false,   -- one Compress cleans backpack + bank when bank is open (issue #60)
  },
  -- FR-43: merged is the default. 'always' is what the window menu's Show stacks toggle writes.
  -- 'session' and 'vendor' (docs/04) arrive with the mode picker, not before it.
  stacking = { showStacks = 'merged' },
  -- FR-47 / issue #39: closing the bags is what clears new-ness, which is what empties the New
  -- section. false leaves the hover as the only thing that takes an item out of it.
  display = { clearNewOnClose = true, showEmptySections = false },
  debug = false,
}

--- One tradeskill category: `type = "Trade Goods"` and one of these `subtype` strings. They all
--- share priority 15 because each accepts a disjoint set of subtypes, so no item can reach a
--- second one. `type` is pinned on purpose — 'Cloth' and 'Leather' are Armor subtypes too, and
--- without it a cloth shirt sorts as tailoring material.
---
--- `bagFamily` (issue #44) is the specialty bag the category pairs with for its own free-slot
--- count: the Herbs section counts the herb bag's empty slots. It is left off where the client has
--- no bag of that trade to count — Cloth and Cooking have a subtype each and no bag of their own.
local function tradeskill(subtypes, bagFamily)
  local anySubtype = { op = 'any', children = {} }
  for _, subtype in ipairs(subtypes) do
    anySubtype.children[#anySubtype.children + 1] = { field = 'subtype', cmp = '=', value = subtype }
  end
  return {
    kind = 'rules', enabled = true,
    bagFamily = bagFamily,
    rules = { op = 'all', children = { { field = 'type', cmp = '=', value = 'Trade Goods' }, anySubtype } },
  }
end

--- The M1/M2 layout, written as data so the schema is exercised from day one (docs/06 M1).
--- Array order in `windows` IS screen order, bottom-most first (issue #28 decision 4).
local DEFAULT_PROFILE = {
  windows = {
    {
      id = 'w1',
      name = 'Backpack',
      kind = 'backpack',
      priority = 1,
      openWithAll = true,
      columns = 5,
      compact = false,
      scale = 1.0,
      sections = {
        { id = 's_new', name = 'New', categories = { 'New' }, duplicate = true },
        { id = 's1', name = 'Junk', categories = { 'Junk' } },
        { id = 's2', name = 'Armor', categories = { 'Armor' } },
        { id = 's11', name = 'Keyring', categories = { 'Keyring' } },
        { id = 's3', name = 'Everything else', categories = { 'Unmatched Items' } },
      },
    },
    {
      id = 'w2',
      name = 'Quests',
      kind = 'backpack',
      priority = 2,
      openWithAll = true,
      columns = 5,
      compact = false,
      scale = 1.0,
      sections = {
        { id = 's4', name = 'Quest Items', categories = { 'Quest Items' }, priority = 1 },
      },
    },
    -- Issue #41: Consumables and Tradeskills go between Quests and Tools. Array order IS screen
    -- order, so they are inserted here rather than appended and re-sorted. Window ids stay put.
    {
      id = 'w4',
      name = 'Consumables',
      kind = 'backpack',
      priority = 3,
      openWithAll = true,
      columns = 5,
      compact = false,
      scale = 1.0,
      sections = {
        { id = 's6', name = 'Consumables', categories = { 'Consumables' } },
      },
    },
    {
      id = 'w5',
      name = 'Tradeskills',
      kind = 'backpack',
      priority = 4,
      openWithAll = true,
      columns = 5,
      compact = false,
      scale = 1.0,
      -- One section per tradeskill (FR-11). flow.Layout drops the sections with nothing in them,
      -- so a character carrying only herbs gets one header here, not seven.
      sections = {
        { id = 's7', name = 'Herbs', categories = { 'Tradeskills.Herbs' } },
        { id = 's8', name = 'Ore', categories = { 'Tradeskills.Ore' } },
        { id = 's9', name = 'Leather', categories = { 'Tradeskills.Leather' } },
        { id = 's10', name = 'Cloth', categories = { 'Tradeskills.Cloth' } },
        { id = 's12', name = 'Elements', categories = { 'Tradeskills.Elements' } },
        { id = 's13', name = 'Engineering', categories = { 'Tradeskills.Parts' } },
        { id = 's14', name = 'Cooking', categories = { 'Tradeskills.Cooking' } },
        { id = 's15', name = 'Fishing', categories = { 'Tradeskills.Fishing' } },
      },
    },
    -- Issue #57: Equipment bag between Tradeskills and Tools, one section per equipment set.
    -- Categories are created dynamically in data/equipment.lua (wildcard 'Equipment.*').
    {
      id = 'w11',
      name = 'Equipment',
      kind = 'backpack',
      priority = 5,
      openWithAll = true,
      columns = 5,
      compact = false,
      scale = 1.0,
      sections = {
        { id = 's29', name = 'Equipment', categories = { 'Equipment.*' } },
      },
    },
    {
      id = 'w3',
      name = 'Tools',
      kind = 'backpack',
      priority = 6,
      openWithAll = true,
      columns = 5,
      compact = false,
      scale = 1.0,
      sections = {
        { id = 's5', name = 'Tools', categories = { 'Tools' } },
      },
    },
    -- Issue #47: the bank half, a copy of the five windows above with `kind = "bank"` — same
    -- sections, same bindings, same order. They only reach the screen while the bank is open
    -- (FR-13, AC-13; data/pipeline.lua is the gate).
    -- shortcut: a literal copy rather than a copy command. `window.copy` (FR-10b) and linked windows
    -- (FR-10c) are what make a user's own windows copy and stay in step; until then a bank window
    -- diverges by hand.
    {
      id = 'w6',
      name = 'Bank',
      kind = 'bank',
      priority = 6,
      openWithAll = true,
      columns = 5,
      compact = false,
      scale = 1.0,
      sections = {
        { id = 's16', name = 'Junk', categories = { 'Junk' } },
        { id = 's17', name = 'Armor', categories = { 'Armor' } },
        { id = 's31', name = 'Keyring', categories = { 'Keyring' } },
        { id = 's18', name = 'Everything else', categories = { 'Unmatched Items' } },
      },
    },
    {
      id = 'w7',
      name = 'Bank Quests',
      kind = 'bank',
      priority = 7,
      openWithAll = true,
      columns = 5,
      compact = false,
      scale = 1.0,
      sections = {
        { id = 's19', name = 'Quest Items', categories = { 'Quest Items' }, priority = 1 },
      },
    },
    {
      id = 'w8',
      name = 'Bank Consumables',
      kind = 'bank',
      priority = 8,
      openWithAll = true,
      columns = 5,
      compact = false,
      scale = 1.0,
      sections = {
        { id = 's20', name = 'Consumables', categories = { 'Consumables' } },
      },
    },
    {
      id = 'w9',
      name = 'Bank Tradeskills',
      kind = 'bank',
      priority = 9,
      openWithAll = true,
      columns = 5,
      compact = false,
      scale = 1.0,
      sections = {
        { id = 's21', name = 'Herbs', categories = { 'Tradeskills.Herbs' } },
        { id = 's22', name = 'Ore', categories = { 'Tradeskills.Ore' } },
        { id = 's23', name = 'Leather', categories = { 'Tradeskills.Leather' } },
        { id = 's24', name = 'Cloth', categories = { 'Tradeskills.Cloth' } },
        { id = 's25', name = 'Elements', categories = { 'Tradeskills.Elements' } },
        { id = 's26', name = 'Engineering', categories = { 'Tradeskills.Parts' } },
        { id = 's27', name = 'Cooking', categories = { 'Tradeskills.Cooking' } },
        { id = 's28', name = 'Fishing', categories = { 'Tradeskills.Fishing' } },
      },
    },
    -- Issue #57: Bank Equipment bag between Bank Tradeskills and Bank Tools.
    {
      id = 'w12',
      name = 'Bank Equipment',
      kind = 'bank',
      priority = 11,
      openWithAll = true,
      columns = 5,
      compact = false,
      scale = 1.0,
      sections = {
        { id = 's30', name = 'Equipment', categories = { 'Equipment.*' } },
      },
    },
    {
      id = 'w10',
      name = 'Bank Tools',
      kind = 'bank',
      priority = 12,
      openWithAll = true,
      columns = 5,
      compact = false,
      scale = 1.0,
      sections = {
        { id = 's28', name = 'Tools', categories = { 'Tools' } },
      },
    },
  },
  categories = {
    -- Issue #39: the New section (docs/02 FR-21 lists `isNew` in the v1 field set). `duplicate = true`
    -- lives on the section (w1/s_new), not the category: a new item stays in the category its own
    -- rules put it in -- the same slot is drawn in both places (FR-15). The rule is the client's own
    -- flag as the harvest recorded it (data/harvest.lua); this is a category with a real rule, not a
    -- code path.
    ['New'] = {
      kind = 'rules',
      enabled = true,
      rules = { op = 'all', children = { { field = 'isNew', cmp = '=', value = true } } },
    },
    ['Quest Items'] = {
      kind = 'rules',
      enabled = true,
      -- The same flag the tooltip's red "Quest item" line comes from: the harvest reads it from
      -- C_Container.GetContainerItemQuestInfo, not from the tooltip.
      rules = { op = 'all', children = { { field = 'isQuestItem', cmp = '=', value = true } } },
    },
    ['Tools'] = {
      kind = 'manual',
      enabled = true,
      itemIDs = { [2901] = true, [6948] = true },   -- Mining Pick, Hearthstone
    },
    ['Junk'] = {
      kind = 'rules',
      enabled = true,
      rules = { op = 'all', children = { { field = 'quality', cmp = '=', value = 0 } } },
    },
    -- Items the client keeps in the keyring (container index KEYRING_CONTAINER). The harvest
    -- stamps every slot with its container's kind as `containerKind`, so this matches items by
    -- where they live: no item-ID list to maintain, and a key moved out of the keyring leaves
    -- the category on its own.
    ['Keyring'] = {
      kind = 'rules',
      enabled = true,
      rules = { op = 'all', children = { { field = 'containerKind', cmp = '=', value = 'keyring' } } },
    },
    -- Issue #41: Consumables owns every type "Consumable" / subtype "Potions", Refreshing Spring Water (159) "Food &
    -- Drink" and Linen Bandage (1251) "Bandages". One rule over the whole class covers all three
    -- plus the subtypes this character carries nothing of (flasks, elixirs, scrolls).
    ['Consumables'] = {
      kind = 'rules',
      enabled = true,
      rules = { op = 'all', children = { { field = 'type', cmp = '=', value = 'Consumable' } } },
    },
    -- Every subtype here is measured. `/bos test 41` (2026-10-20, build 1.60.1 70450) dumped the
    -- client's own tables: Trade Goods has subclasses Parts, Cloth, Leather, Metal & Stone, Cooking,
    -- Herb, Elemental, Other and Enchanting; Consumable has Potions, Elixirs, Flasks, Draughts,
    -- Scrolls, Food & Drink, Bandages, Explosives, Devices, Permanent and Other — so the one
    -- `type = "Consumable"` rule above covers every consumable the issue names.
    --
    -- No Gems category: subclass 4 (Jewelcrafting) is **absent** from this client's Trade Goods
    -- table and class 3 is `Jewelry(OBSOLETE)`, so there is nothing to match. Where gems actually
    -- live is `/bos test owners`'s to say the moment one is in a bag.
    --
    -- No Alchemy or Inscription category either. Alchemy reagents *are* the Herb and Elemental
    -- subtypes here, and Inscription has no subclass at all — "Alchemy" exists only as a **Recipe**
    -- subtype (class 9), which is the book, not the reagents.
    ['Tradeskills.Herbs'] = tradeskill({ 'Herb' }, BAG.Herb),
    ['Tradeskills.Ore'] = tradeskill({ 'Metal & Stone' }, BAG.Mining),
    ['Tradeskills.Leather'] = tradeskill({ 'Leather' }, BAG.Leatherworking),
    ['Tradeskills.Cloth'] = tradeskill({ 'Cloth' }),
    ['Tradeskills.Elements'] = tradeskill({ 'Elemental', 'Enchanting' }, BAG.Enchanting),
    ['Tradeskills.Parts'] = tradeskill({ 'Parts' }, BAG.Engineering),
    ['Tradeskills.Cooking'] = tradeskill({ 'Cooking' }),
    -- Fishing has no subtype rule to hang on: the client files the pole and its trinket under
    -- their own types, so this one is the item list. `_showEmpty` keeps the section drawn while
    -- the bag holds no tackle -- it is where you drop the next one.
    ['Tradeskills.Fishing'] = {
      kind = 'manual',
      enabled = true,
      itemIDs = { [6256] = true, [6529] = true },   -- Fishing Pole, Shiny Bauble
      _showEmpty = true,
    },
    ['Armor'] = {
      kind = 'rules',
      enabled = true,
      rules = { op = 'all', children = { { field = 'type', cmp = '=', value = 'Armor' } } },
    },
    -- FR-16: the catch-all is a real category, not a special-cased code path.
    ['Unmatched Items'] = {
      kind = 'rules',
      enabled = true,
      rules = { op = 'all', children = { { field = 'none', cmp = '=', value = true } } },
    },
  },
  settings = DEFAULT_SETTINGS,
}

local function deepCopy(value)
  if type(value) ~= 'table' then return value end
  local copy = {}
  for k, v in pairs(value) do copy[k] = deepCopy(v) end
  return copy
end

--- Migrations are numbered, additive, pure functions over the profile table (docs/04). A preset
--- field added to the schema is backfilled here: a profile written before it existed would leave
--- the feature that reads it silently off for anyone already playing.
local MIGRATIONS = {
  -- Issue #44: the tradeskill presets pair with a specialty bag.
  [2] = function(profile)
    local presetFamilies = {
      ['Tradeskills.Herbs'] = BAG.Herb,
      ['Tradeskills.Ore'] = BAG.Mining,
      ['Tradeskills.Leather'] = BAG.Leatherworking,
      ['Tradeskills.Elements'] = BAG.Enchanting,
      ['Tradeskills.Parts'] = BAG.Engineering,
    }
    for name, family in pairs(presetFamilies) do
      local category = profile.categories and profile.categories[name]
      if category and category.bagFamily == nil then category.bagFamily = family end
    end
  end,

  -- Issue #47: a profile written before the bank windows existed gets the preset bank half. The
  -- guard is what keeps a deliberate deletion from coming back: migrations run once per profile.
  -- shortcut: the preset is copied in rather than derived from the profile's own windows, so a
  -- profile whose backpack windows are not the preset gets preset twins. FR-10b's `window.copy`
  -- (M5 configure mode) is the thing that copies a user's own windows.
  [3] = function(profile)
    profile.windows = profile.windows or {}
    for _, window in ipairs(profile.windows) do
      if window.kind == 'bank' then return end
    end
    for _, preset in ipairs(DEFAULT_PROFILE.windows) do
      if preset.kind == 'bank' then
        profile.windows[#profile.windows + 1] = deepCopy(preset)
      end
    end
  end,

  -- Issue #52: backfill collapsed = false for all existing sections.
  [4] = function(profile)
    for _, window in ipairs(profile.windows or {}) do
      for _, section in ipairs(window.sections or {}) do
        if section.collapsed == nil then
          section.collapsed = false
        end
      end
    end
  end,

  -- Issue #57: add Equipment and Bank Equipment windows to profiles created before the Equipment bag feature.
  [5] = function(profile)
    profile.windows = profile.windows or {}
    local hasEquipment = false
    for _, window in ipairs(profile.windows) do
      if window.id == 'w11' or window.id == 'w12' then
        hasEquipment = true
        break
      end
    end
    if not hasEquipment then
      for _, preset in ipairs(DEFAULT_PROFILE.windows) do
        if preset.id == 'w11' or preset.id == 'w12' then
          profile.windows[#profile.windows + 1] = deepCopy(preset)
        end
      end
    end
  end,

  -- Tradeskills.Fishing: the category and its two sections, for a profile written before they
  -- existed.
  [6] = function(profile)
    profile.categories = profile.categories or {}
    if not profile.categories['Tradeskills.Fishing'] then
      profile.categories['Tradeskills.Fishing'] = deepCopy(DEFAULT_PROFILE.categories['Tradeskills.Fishing'])
    end
    for _, window in ipairs(profile.windows or {}) do
      if window.id == 'w5' or window.id == 'w9' then
        local sectionID = window.id == 'w5' and 's15' or 's28'
        local hasFishing = false
        for _, section in ipairs(window.sections or {}) do
          if section.id == sectionID then hasFishing = true break end
        end
        if not hasFishing then
          window.sections[#window.sections + 1] = {
            id = sectionID, name = 'Fishing', categories = { 'Tradeskills.Fishing' }, collapsed = false,
          }
        end
      end
    end
  end,

  -- A first cut of migration 6 wrote the Fishing sections into w4 and w7 (Consumables and Bank
  -- Quests). A profile that ran it gets them back out; the w5 and w9 sections are the right ones
  -- and stay. Filtered by id, so a section the player made themselves is never swept up.
  [7] = function(profile)
    for _, window in ipairs(profile.windows or {}) do
      if window.id == 'w4' or window.id == 'w7' then
        local kept = {}
        for _, section in ipairs(window.sections or {}) do
          if section.id ~= 's15' and section.id ~= 's28' then kept[#kept + 1] = section end
        end
        window.sections = kept
      end
    end
  end,

  -- Issue #39: add New category and New section to profiles created before the New items feature.
  [8] = function(profile)
    profile.categories = profile.categories or {}
    if not profile.categories['New'] then
      profile.categories['New'] = deepCopy(DEFAULT_PROFILE.categories['New'])
    end
    for _, window in ipairs(profile.windows or {}) do
      if window.id == 'w1' then
        local hasNew = false
        for _, section in ipairs(window.sections or {}) do
          if section.id == 's_new' then hasNew = true break end
        end
        if not hasNew then
          -- Insert at position 1 (top of backpack)
          table.insert(window.sections, 1, { id = 's_new', name = 'New', categories = { 'New' }, duplicate = true, collapsed = false })
        end
      end
    end
  end,

  -- A first cut of the New category carried a `none` leaf, which is true for every item at the top
  -- of the ladder -- so every item landed in the New section -- and carried its setting as
  -- `newItems.clearOnClose` instead of the `display.clearNewOnClose` (docs/04 §settings) FR-47 is
  -- written against. A profile that ran migration 8 gets both put back.
  [9] = function(profile)
    local cat = profile.categories and profile.categories['New']
    local leaf = cat and cat.rules and cat.rules.children and cat.rules.children[1]
    if leaf and leaf.field == 'none' then
      cat.rules = deepCopy(DEFAULT_PROFILE.categories['New'].rules)
    end
    local settings = profile.settings
    if settings and settings.newItems then
      settings.display = settings.display or {}
      if settings.display.clearNewOnClose == nil then
        settings.display.clearNewOnClose = settings.newItems.clearOnClose
      end
      settings.newItems = nil
    end
  end,

  -- Issue #78: add the Keyring category and its section to profiles created before them.
  [10] = function(profile)
    profile.categories = profile.categories or {}
    if not profile.categories['Keyring'] then
      profile.categories['Keyring'] = deepCopy(DEFAULT_PROFILE.categories['Keyring'])
    end
    for _, window in ipairs(profile.windows or {}) do
      local sectionID = window.id == 'w1' and 's11' or window.id == 'w6' and 's31'
      if sectionID then
        local hasKeyring = false
        for _, section in ipairs(window.sections or {}) do
          if section.id == sectionID then hasKeyring = true break end
        end
        if not hasKeyring then
          window.sections[#window.sections + 1] = {
            id = sectionID, name = 'Keyring', categories = { 'Keyring' }, collapsed = false,
          }
        end
      end
    end
  end,

  -- Issue #105: profiles written before the __catchall → 'Unmatched Items' rename kept the
  -- legacy category and its section bindings. The legacy name no longer behaves as the phase-B
  -- catch-all: classify walks it in name order (last) and its none-rule matches unmatched items,
  -- so its section claims them in phase A — ahead of a direct-item section in a later window.
  -- Rename the category key and every binding.
  [11] = function(profile)
    profile.categories = profile.categories or {}
    local legacy = profile.categories['__catchall']
    if legacy then
      profile.categories['__catchall'] = nil
      if not profile.categories['Unmatched Items'] then
        profile.categories['Unmatched Items'] = legacy
      end
    end
    for _, window in ipairs(profile.windows or {}) do
      for _, section in ipairs(window.sections or {}) do
        for i, binding in ipairs(section.categories or {}) do
          if binding == '__catchall' then section.categories[i] = 'Unmatched Items' end
        end
      end
    end
  end,

}

function db.Migrate()
  while db.sv.version < db.CURRENT_VERSION do
    local next = db.sv.version + 1
    local migrate = MIGRATIONS[next]
    if not migrate then
      log.Error('no migration for schema version ' .. next .. ', leaving data as-is')
      return
    end
    for _, profile in pairs(db.sv.profiles) do
      migrate(profile)
    end
    db.sv.version = next
  end
end

function db.Initialize()
  BagsOfSortingDB = BagsOfSortingDB or {}
  db.sv = BagsOfSortingDB
  -- A file we created ourselves is already at the current schema; only a file from an older
  -- build of the addon needs migrations run against it.
  db.sv.version = db.sv.version or db.CURRENT_VERSION
  db.sv.global = db.sv.global or {}
  db.sv.profiles = db.sv.profiles or {}

  if not db.sv.profiles.Default then
    db.sv.profiles.Default = deepCopy(DEFAULT_PROFILE)
  end
  db.Migrate()

  local settings = db.Settings()
  for key, value in pairs(DEFAULT_SETTINGS) do
    if settings[key] == nil then settings[key] = deepCopy(value) end
  end
  log.SetDebug(settings.debug)
end

---@return any
function db.Profile()
  return db.sv.profiles.Default
end

---@return BoSSettings
function db.Settings()
  local profile = db.Profile()
  profile.settings = profile.settings or deepCopy(DEFAULT_SETTINGS)
  return profile.settings
end

---@return table<string, any>
function db.Categories()
  return db.Profile().categories
end

---@return any[]
function db.Windows()
  return db.Profile().windows
end

--- Open or close every window. A closed window is out of the model, so no refresh reopens it;
--- the window's own X writes the same `hidden` flag (FR-41).
---@param open boolean
function db.SetWindowsOpen(open)
  for _, window in ipairs(db.Windows()) do
    -- `open and nil or true` is always true, which is what this avoids: clear the flag or set
    -- it, explicitly.
    if open then
      window.hidden = nil
    else
      window.hidden = true
    end
  end
end

--- `category.setEnabled` (docs/05 §Commands): the model half of "disable this category". A disabled
--- category stops owning items (classify.Ordered skips it) and keeps its data, so re-enabling it
--- puts them back. The category editor row that calls this is M3; until then this is the only way
--- to flip one, and it is what the headless harness exercises.
---@param name string
---@param enabled boolean
---@return boolean changed
function db.SetCategoryEnabled(name, enabled)
  local cat = db.Categories()[name]
  if not cat then return false end
  if (cat.enabled ~= false) == (enabled ~= false) then return false end
  cat.enabled = enabled
  db.NotifyModelChanged()
  return true
end

--- `section.setDuplicate` (docs/05 §Interaction inventory): whether the section may draw an
--- item another section already placed (FR-15). The shipped New section is the one duplicate
--- section; everything else defaults to false.
---@param windowID string
---@param sectionID string
---@param duplicate boolean
---@return boolean changed
function db.SetSectionDuplicate(windowID, sectionID, duplicate)
  for _, window in ipairs(db.Windows()) do
    if window.id == windowID then
      for _, section in ipairs(window.sections or {}) do
        if section.id == sectionID then
          if (section.duplicate == true) == (duplicate == true) then return false end
          section.duplicate = duplicate or nil
          db.NotifyModelChanged()
          return true
        end
      end
      return false
    end
  end
  return false
end

--- Add a manual item ID to a category (issue #71). Refuses rule-based categories and IDs the
--- category already owns. Commits immediately via NotifyModelChanged; the caller triggers the
--- repaint with pipeline.Refresh (db must not require Pipeline -- circular require risk).
---@param name string
---@param itemID integer
---@return boolean added
function db.AddItemToCategory(name, itemID)
  local cat = db.Categories()[name]
  if not cat or cat.kind ~= 'manual' then return false end
  cat.itemIDs = cat.itemIDs or {}
  if cat.itemIDs[itemID] then return false end
  cat.itemIDs[itemID] = true
  db.NotifyModelChanged()
  return true
end

--- Remove a manual item ID from a category (issue #71). Refuses rule-based categories and IDs
--- the category does not own. Commits immediately via NotifyModelChanged.
---@param name string
---@param itemID integer
---@return boolean removed
function db.RemoveItemFromCategory(name, itemID)
  local cat = db.Categories()[name]
  if not cat or cat.kind ~= 'manual' or not cat.itemIDs then return false end
  if not cat.itemIDs[itemID] then return false end
  cat.itemIDs[itemID] = nil
  db.NotifyModelChanged()
  return true
end

--- Add a new category (issue #71). Refuses duplicate names. Manual categories start with an
--- empty item ID list; rule-based categories start with no rules. Commits immediately.
---@param name string
---@param kind string  -- 'manual' | 'rules'
---@return boolean added
function db.AddCategory(name, kind)
  local cats = db.Categories()
  if not name or name:trim() == '' then return false end
  name = name:trim()
  if cats[name] then return false end
  if kind ~= 'manual' and kind ~= 'rules' then kind = 'manual' end
  local cat = { kind = kind, enabled = true }
  if kind == 'manual' then cat.itemIDs = {} end
  cats[name] = cat
  db.NotifyModelChanged()
  return true
end

--- Remove a category (issue #71). Refuses Unmatched Items and unknown names. Commits immediately.
--- Items that belonged to it fall through to the catchall on the next classify.
---@param name string
---@return boolean removed
function db.RemoveCategory(name)
  local cats = db.Categories()
  if not name or name == 'Unmatched Items' then return false end
  if not cats[name] then return false end
  cats[name] = nil
  db.NotifyModelChanged()
  return true
end

--- A dragged window keeps its saved point, and that point is the only thing that overrides the
--- layout rule (FR-41). The placement tests need the default placement, so this hands the windows
--- back to it. It clears nothing else: `hidden`, sections and scale stay as they are.
---@return number cleared
function db.ClearPositions()
  local cleared = 0
  for _, window in ipairs(db.Windows()) do
    if window.position then
      window.position = nil
      cleared = cleared + 1
    end
  end
  return cleared
end

--- `stacking.setShowStacks` (docs/05 §Interaction inventory, FR-43): 'merged' folds every partial
--- stack of one item into a single button carrying the true total; 'always' draws each stack on its
--- own button. Only these two modes exist until the mode picker arrives.
---@param mode string  -- 'merged' | 'always'
---@return boolean changed
function db.SetShowStacks(mode)
  local stacking = db.Settings().stacking
  if stacking.showStacks == mode then return false end
  stacking.showStacks = mode
  db.NotifyModelChanged()
  return true
end

--- Issue #60: when the bank is open, one Compress cleans both backpack and bank. Off cleans only
--- the container the window represents.
---@param enabled boolean
---@return boolean changed
function db.SetSortBankWithBackpack(enabled)
  local sorting = db.Settings().sorting
  if sorting.sortBankWithBackpack == enabled then return false end
  sorting.sortBankWithBackpack = enabled
  db.NotifyModelChanged()
  return true
end

--- Issue #60: Compress stacks using Blizzard's sort API. Combat-gated: refuse in
--- combat (the API is protected). Forever exposes `C_Container.SortBags()` for backpack
--- and (when present) `C_Container.SortBankBags()` for bank; `CleanUpBags`/`CleanUpBankBags`
--- do not exist on this client. One click runs the right API for the window's container.
---@param kind string  -- 'backpack' | 'bank'
function db.Compress(kind)
  if InCombatLockdown() then
    log.Error('compress refused: in combat')
    return
  end
  local harvesting = addon:GetModule('Harvest')
  local sorting = db.Settings().sorting
  local function clean(which)  -- 'Bags' | 'BankBags'
    local api = client.get('sort' .. which)
    if not api then
      log.Error('compress refused: this client has no bag-sort API')
      return false
    end
    api()
    return true
  end
  local ran = false
  if kind == 'bank' and harvesting.BankOpen() and sorting.sortBankWithBackpack then
    ran = clean('Bags') or ran
    ran = clean('BankBags') or ran
  elseif kind == 'bank' then
    ran = clean('BankBags') or clean('Bags')
  else
    ran = clean('Bags')
  end
  if ran then
    print('|cff00ff00BagsOfSorting|r: compressed ' .. kind)
  else
    print('|cffff0000BagsOfSorting|r: compress is not available on this client')
  end
end

--- FR-47 / issue #39: the window menu's Clear New on Close. Off leaves the New section tracking the
--- client's own list, so a hover is the only thing that takes an item out of it.
---@param enabled boolean
---@return boolean changed
function db.SetClearNewOnClose(enabled)
  local display = db.Settings().display
  if display.clearNewOnClose == enabled then return false end
  display.clearNewOnClose = enabled
  -- Turning the mode off starts the record clean: from there only a hover clears, and a record kept
  -- from the mode that was clearing on close would otherwise list items the player already hovered
  -- away (docs/08).
  local harvest = addon:GetModule('Harvest')
  if not enabled then
    harvest.ClearNewItemSession()
    harvest.ClearHoveredNewItems()
  end
  db.NotifyModelChanged()
  return true
end

--- Show sections that hold nothing: header only, no cells under it.
---@param enabled boolean
---@return boolean changed
function db.SetShowEmptySections(enabled)
  local display = db.Settings().display
  if display.showEmptySections == enabled then return false end
  display.showEmptySections = enabled
  db.NotifyModelChanged()
  return true
end

--- The layout model changed: ask the pipeline to re-run (FR-26's entry point).
function db.NotifyModelChanged()
  addon:GetModule('Events').Emit('BOS_MODEL_CHANGED')
end

return db
