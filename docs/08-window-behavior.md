# 08 — Window behavior on the Forever client

What our windows do, and the rules that follow from it. The client facts and their measurements live in
the `wow-forever-api` skill (`../.agents/skills/wow-forever-api/references/`); this file carries only the
decisions that belong to BagsOfSorting. Read the reference for evidence, this file for the rule.

---

## Placement

| Rule | Why |
|---|---|
| The stack anchors bottom-right to `ContainerFrameCombinedBags`' bottom-right, **shifted 10 px left** | reproduces the client's own gap from the screen edge; right-aligning to its corner is what the flush look is (`containers-and-bags.md` §bag bar) |
| When that window is closed, the stack anchors to `MainMenuBarBackpackButton` instead | a player who uses our windows has usually closed Blizzard's bag window, so this is a live path, not an edge case (issue #32, #30, #18) |
| Never anchor above the bag bar | Camelot's `BagsBar` is configurable and the test account runs it **vertical**, where `BagsBar:GetTop()` measures 317 px — the stack lands flush to the right edge with no margin (`docs/reference/window-placement-flush-right-vertical-bar.png`, issue #28) |
| Placement is a **port** of Blizzard's layout loop, never a call to it | `UpdateContainerFrameAnchors()` reads `ContainerFrameSettingsManager:GetBagsShown()` and its constants are `local` to the file (hard rule 8, `containers-and-bags.md`) |
| Anything that hides Blizzard's container frames iterates `NUM_CONTAINER_FRAMES`, not `NUM_TOTAL_BAG_FRAMES` | 6 or 7 frames on this client; a hide bounded at 5 left the tradeskill bag window open at a vendor (issue #38) |

`layout/anchors.lua` owns the anchor rule; `layout/flow.lua` owns the stack.

## Suppression: an interaction opens ours and keeps Blizzard's closed

`core/interactions.lua` opens our windows and hides Blizzard's bag windows whenever an interaction
(vendor, bank, auction house, mailbox) opens a Blizzard panel, and restores on close.

- The vendor events on this client are `MERCHANT_SHOW` / `MERCHANT_CLOSED` — both with no payload
  (`containers-and-bags.md`).
- The bank events are `BANKFRAME_OPENED` / `BANKFRAME_CLOSED`.
- The mailbox and auction house use `PLAYER_INTERACTION_MANAGER_FRAME_SHOW` / `PLAYER_INTERACTION_MANAGER_FRAME_HIDE`
  with interaction types `MailInfo` and `Auctioneer` (`MailFrame.lua`, `Blizzard_AuctionHouseFrame.lua`).
  `MAIL_SHOW` / `AUCTION_HOUSE_SHOW` are C++ events that don't fire reliably on this client, so the
  player-interaction events are used instead.
- Hiding Blizzard's bag windows costs any of these interactions **nothing**: buy, sell out of our
  window, deposit into the bank grid and withdraw all completed with the ordinary
  `ITEM_LOCK_CHANGED` + `BAG_UPDATE` pair on both sides (issue #38, measured 2026-10-22).
- `ToggleAllBags` is **not hooked**, so a deliberate `CTRL-B` — even while any interaction is open —
  brings the client's frames back and they stay. The player always keeps the real bags (`FR-51`).
- Known shortcut: an interaction opens **our** windows whenever none are open, so `/bos hide`
  immediately before a vendor ends with ours open. Upgrade it when the open/close pair is symmetric.

## Stacking

`frames/window.lua` sets a base level of `CONTENT_BASE = 300`: above every bar and Blizzard's bag
buttons, below the chrome the portrait template carries (400 / 500 / 510). There is no strata trick
available — everything on `UIParent` shares one MEDIUM band and none of it is fixed
(`ui-templates.md` §frame levels). Where our windows overlap Blizzard's own bag window **Blizzard draws
on top**, and that is accepted: the client's bags stay reachable (`FR-51`).

## Chrome and the height floor

`constants.WINDOW_CHROME_HEIGHT = 95` is the floor `layout/flow.lua` measures a window's height against —
it is the bag chrome art's own extent, not a chosen number (`ui-templates.md` §bag window chrome art).
The portrait ring and its medallion arm are one texture, so a window shorter than 95 px puts the arm past
its own bottom edge and into the window below: **accepted for now, open for an art edit** (issue #43,
#31). Hiding the corner pieces on a short window is the rejected fix — the medallion is the window's
identity.

## Money bar

One window carries `ContainerMoneyFrameTemplate` (issue #42): `Pipeline.Assign` gives it to the first
backpack window in screen order — the same single-owner rule as the free-slot count — and it travels when
that window is closed. `flow.Layout` reserves `MONEY_BAR_SPACE` only for the window that draws it, so the
others are 17 px shorter. The template keeps itself current; we add no refresh. Currency info
Currency info is still open work (`FR-48`), and it is not money: it is a carried token, mark or badge, which
the client itself draws on a separate `BackpackTokenFrame` and Blizzard stacks **above** the money bar
(`ui-templates.md` §carried currency). No window of ours draws currency today, and a bank window never
draws currency at all — the client's bank window shows only the price of the next bag slot, and it moves
items rather than money (`FR-62`, issue #10).

## Free-slot indicator

Our count covers containers **0..4** — the backpack plus the four bag slots. The client's own
`C_Container.CalculateTotalNumberOfFreeBagSlots()` is **not** that set: measured 2026-10-22
(`/bos test 44`) it answered 67 while every container we can see — backpack, three bags, keyring —
summed 56 free slots — the excess is the 48-slot bank grid, which joins the client's number even while
the bank is closed (`containers-and-bags.md`). The reagent pouch is harvested and drawn, but its free slots are
counted apart from our number (issue #36); they reach a window through the specialty family the client
reports for the pouch itself, below. The indicator hides when the bag set is full.

The **bank side has its own indicator**, on the base `Bank` window, over the 48-slot grid and the
purchased bank bags (issue #47). It is a separate number from the player's, it exists only while the
bank is open — harvest drops the bank containers on `BANKFRAME_CLOSED` — and it is the same
`PaintEmpty` cell pointing at a real empty bank slot.

Our indicator's count button sets `minDisplayCount = 0` so a count of 1 draws; the pool clears it on
release so item buttons keep Blizzard's behaviour (a stack of 1 shows no number).

A **tradeskill section** carries a count of its own (`FR-44` compact, issue #44): the empty slots of
the specialty bag its category pairs with, not the whole bag set. The pairing is data —
`category.bagFamily`, a preset value on the tradeskill categories (Herbs ↔ herb bag 32, Ore ↔ mining
bag 1024, Leather ↔ leatherworking bag 8, Elements ↔ enchanting bag 64, Engineering ↔ engineering
bag 128) — and the bag is whichever container the client reports that family bit for. Measured on this
client (2026-10-22): the reagent pouch (`Apprentice's Herb Pouch`, index 5) answers **32**, so it feeds
the Herbs section, and a herb bag in a bag slot feeds it the same way; every plain bag and the keyring
answer 0.

No bag of that family equipped, or one with nothing open in it, leaves the section with no count and no
cell. The reverse holds too: **a category with nothing in it is still drawn while its tradeskill bag
has free slots**, because the cell is the drop target and a hidden section hides it (`/bos test 44d`).
A section with no items *and* no bag of its own stays hidden (`AC-16`), and a disabled category keeps
nothing — no items and no pairing.

The cell is one more row at the bottom of that section's block; for an item-less section it is the
block's only row, and the block takes the window's column budget as its width so its title reads like
the others. It draws through the same `PaintEmpty` path as the window-level indicator: the client's own
empty slot with the client's own count text, pointing at a real free slot in that bag, so dropping an
item on it puts the item in that bag. Two numbers on screen at once is intended — the window's is the
bag set (0..4, specialty bags included) and the section's is one bag. `FR-44`'s user-selectable half,
compact count versus individual slots, arrives with the settings pane (docs/05).

## Stack display

Partial stacks of one item draw as one cell carrying the true total — 3 × 20 → one button, 60. That is
`FR-43`'s merged default, and the window context menu's **Show Stacks** entry is what owns the choice.

| Rule | Why |
|---|---|
| Merging happens in `Pipeline.Finish`, after the sort, and changes nothing about which real slot holds what | `FR-43`. The merged record is a **copy** of the item, because a section with `duplicate = true` puts the same harvested record in two sections at once and summing onto the shared record counts it twice (issue #59) |
| One cell per **identity**, not per item id | the group key is the item's hyperlink — enchant, gems, suffix and bonus ids in it — so two pieces of gear with the same id and different stats never hide each other. `stackedCount` is the total the cell shows and `stackCount` the pile of the slot it points at |
| Groups keep the order the sort gave them | a merged cell lands where that item's first stack was, so the sort order the player chose still reads the same |
| The cell points at the **biggest** pile of that identity | every stock handler still resolves a real `bagID + slot` (`frames/item.lua`), so the icon is clickable — it picks up that pile, not the total the count shows. This is BetterBags' stack root (`data/stacks.lua`) and its click behaviour; #60 (`C_Container.CleanUpBags`) is the story that makes the physical bags match the number |
| A total above 9999 draws as `*` | the client's own `GetFormattedItemQuantity` cap on the count fontstring — the same rendering it gives a real oversized stack |
| `showStacks` reads `merged` or `always` today | `always` is what the toggle writes and what the profile keeps; `session` and `vendor` (docs/04) arrive with the mode picker |

## New items

The default backpack window opens with a **New** section (issue #39): a section whose category's rule is the
client's own per-slot new flag as `data/harvest.lua` records it, with `duplicate = true` on the section.

| Rule | Why |
|---|---|
| First section of the default backpack window, and nowhere else | AC-39. The bank mirror does not carry it — what you just picked up is not a bank fact (issue #39) |
| A new item is drawn in **New and in its own category** | `duplicate = true` (FR-15). `Pipeline.Assign` only marks an item as placed by a non-duplicate section, so the New section cannot claim a slot and the category it would otherwise land in still draws it |
| The section follows our record, not the client's list | the client's list is cleared by a hover **and** by any container frame hide — measured on this client at `39c → 39d` (issue #39) — and `C_NewItems` is `IsNewItem` · `RemoveNewItem` · `ClearAll` with no way to put a flag back (`containers-and-bags.md`). The record is `bagID:slot` tagged with the item id, so a later item in that slot is not new |
| Hovering clears the client's flag but never the **listing** | `ContainerFrameItemButton_OnEnter` runs `C_NewItems.RemoveNewItem` on the real slot and our pooled buttons carry that template (issue #35). With *Clear New on Close* on (the default) the record keeps the cell drawn (AC-39); with it off `core/interactions.lua` used to forget the record on hover too, but that moved items out of the New section and caused reflow when the bags were closed and reopened. Hover now leaves the record standing in both modes, so items stay in the New section across close/reopen and do not reflow. That a `hooksecurefunc` sees the call for **our** buttons is source-verified only until issue #39's round 2 |
| Closing the bags empties the record while the setting is on | `ToggleAllBags` / `CloseAllBags` observed with the client's own `IsAnyBagOpen` read after the call (`core/interactions.lua`). The same close has already cleared the client's flags in the client's own doing (`39c → 39d`), so emptying the section in that mode needs no `C_NewItems.ClearAll`. With the setting off the record is what the listing reads, and a hide that took the client's flag leaves our listing standing |
| The glow is the client's and reads the client's list | `frames/item.lua` re-derives it from the template's `UpdateNewItem` on every paint (issue #35), and that method is gated on `C_NewItems.IsNewItem`. So a close or a hover unglows an item our record may still list — measured for the close at `39c → 39d`. Drawing the glow from our own record is `FR-47`'s half at M2 (GitHub milestone), not this story's |
| The record is in memory | a reload rebuilds it from whatever the client still flags, so a hide before a reload does end new-ness for those items |
| An empty New section is not drawn | a section draws for content or for the bag its category pairs with (FR-44); `New` pairs with no bag, so nothing shows when nothing is new (AC-39) |

## Item state we borrow rather than own

| State | Ours |
|---|---|
| New-item glow | `frames/item.lua` calls the template's `UpdateNewItem` on every paint — item slots and the free-slot cell alike — so the glow is re-derived from `C_NewItems` on each refresh instead of inherited by a pooled button (issue #35). A client-side expiry with no `BAG_UPDATE` leaves it until the next refresh; `BAG_NEW_ITEMS_UPDATED` is the event to key on if that ever matters |
| Empty slot look | the template's own `bags-item-slot64` atlas, reached by `SetItemButtonTexture(button, nil)`; our wrapper answers `IsCombinedBagContainer() == false`, so the combined-bags background template never applies (issue #36) |
| Count text | Blizzard's own `Count` fontstring on the button |
| Money | `ContainerMoneyFrameTemplate` |

## Bank windows

The default profile mirrors every preset backpack window as a `kind = "bank"` window: same sections,
same category bindings, same order (issue #47) — bar the **New** section, which is a backpack-side
fact (issue #39). What differs is which half of the character it draws and how it looks.

| Rule | Why |
|---|---|
| A bank window is in the model only while the bank is open | `harvest.SetBankOpen` puts containers 6..14 in the discovered list on `BANKFRAME_OPENED` and drops them on `BANKFRAME_CLOSED` — opening fires no container event, so nothing else reveals them. A bank window past that is a frame around nothing (FR-13, AC-13) |
| A window draws only its own side of the character | the harvest is one flat list and the classifier never reads a container, so `item.containerKind` decides the owner in `Pipeline.Assign`. Left out, the default backpack window's catch-all claims the bank's items and the bank windows draw the leftovers (AC-13) |
| The bag-set free-slot count is one window **per side** | the base `Bank` window carries the bank's number (grid plus bank bags) the way the default Backpack window carries the player's (#36, #47). Only the backpack side carries the money bar — a bank window is not a purse (#42) |
| A section counts the bag of its family **on its own side** | an equipped herb bag feeds the backpack Herbs section and a herb bag in a bank slot feeds the bank one; the two never sum into one number (#44, #47) |
| Blue panel and border, bank-tab corner icon | the bank windows are otherwise the same panels as the backpack windows, so they have to be told apart at a glance. The corner is `Interface/ICONS/INV_SideTab_Bank_c60` — the icon `BankPageTabTemplate` gives the bank's own Page tab; the tab **data** is a question mark (`ui-templates.md`). Measured 2026-10-22 (`/bos test 47`): the blue lands, `bg … rgba 0.07 0.09 0.29 0.80` on a bank window against `0.12 0.12 0.13 0.80` on the backpack windows |
| The bank half is a literal copy of the preset | `window.copy` (FR-10b) and linked windows (FR-10c) are what copy a **user's** windows and keep them in step; until those land a bank window diverges by hand, and migration 3 copies the preset into a profile that has no bank windows |
| Search box | only the default Backpack window draws one, below the items and just above the money bar (issue #33, FR-50) — no duplicated search bar on every window. The query calls `C_Container.SetItemSearch(text)` so the client's own bag buttons agree with ours, and we dim our drawn items that don't match with `ItemButtonUtil.GetItemContextMatchResultForItem` — Blizzard dims non-matches rather than hiding them, and so do we. One query drives every window, so searching in Backpack dims bank-window items too; bank windows only exist while the bank is open — a closed bank has no data to search (`FR-109`). Nothing is persisted: the query lives in memory and dies on reload. |

## Harvest consequences that show up in the UI

- **Nothing per-bag is keyed on a bag slot index.** The client re-slots equipped bags, and an empty middle
  bag slot is no container rather than a 0-slot one (`containers-and-bags.md`). Per-bag identity is the
  item (`data/harvest.lua`, issues #2, #25, #36).
- **The bank half of the container list exists only while the bank is open.** `harvest.Discover()` on
  `BANKFRAME_OPENED` — opening fires no container event — and `harvest.Invalidate()` on
  `BANKFRAME_CLOSED` (AC-13). A list built at login legitimately holds no bank container.
- **A bank window cannot be labelled after the bag it holds**: `GetBagName` returns `Bank` for the grid and
  for every purchased bag. The bank is one paged view over indices 6..14 (issue #25).
- Refresh keys on `BAG_UPDATE(containerID)`; `ITEM_LOCK_CHANGED` is detail, not the trigger (issue #27).

## WoW UI measurement gotchas

These are client behaviors that cost rounds of trial-and-error; they are recorded here so the next
agent does not repeat them.

- **`GetStringWidth()` returns 0 on hidden/unpositioned font strings.** You cannot measure a label's
  rendered width before it has been shown and positioned by the client. Always `Show()` + `SetPoint()`
  first, then call `GetStringWidth()`; fall back to a `textWidth()` estimate only when it returns 0.
  (Issue #71 category editor item links: `max(GetStringWidth(), textWidth())` measured before show
  caused item collisions; fixed by measuring after `Show`+`SetPoint`.)
- **`BasicFrameTemplateWithInset` gives `TitleText` and a NineSlice border for free.**
  `DialogBorderTranslucentTemplate` requires a manual title font string and a separate child border
  frame — more error-prone, no benefit for a standard dialog. (Issue #71: HUD Edit Mode template was
  tried and reverted to `BasicFrameTemplateWithInset`.)
- **`textWidth()` is a conservative estimate, not exact.** `GetStringWidth()` is exact for the loaded
  font but only after layout. Use `GetStringWidth()` post-show, with `textWidth()` as the fallback.
  (Issue #71: six rounds on item-link width before the Show-before-measure pattern stuck.)

Record new gotchas here as they are found, with the issue that taught them.
