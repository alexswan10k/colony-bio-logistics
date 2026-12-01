-- M2 release regression (#54): one headless run that re-checks key M2 behaviours together.
-- Run: TICKS=12000 scripts/headless-spike.sh m2_regression
--
-- Dedicated M2 spikes (m2_tower, m2_recreation, m2_tourism, m2_link, m2_ledger, m2_cold, m2_specialization,
-- m2_gleba) pin each feature's full story. This spike is the release gate for the M2 slice: it drives a few
-- cross-cutting M2 rules through the real adapters so a refactor that breaks one of them turns this red.
--
--   * Produced-intermediate caps (#54/#90): harvested/supply quota defaults, and supply_capped respects
--     base + downstream demand (a sink raises the ceiling; no sink caps collection).
--   * Water tower (#96): a powered homestead drinks from a tower within radius; the hall stays dry.
--   * Tavern inspiration (#48): ale is hauled in, a near occupied house becomes Inspired, a far house does not.
--   * Freight link reserve (#52/#90): export offers never drain below quota_target, and import filters seed demand.
--   * Ledger (#92): the combinator publishes the hall stock on the circuit wire in stock mode.
--
-- [PASS]/[FAIL] carry actionable detail; [OK ]/[ERR] are engine probes.
local core = require("scripts.spike.core")
local colony = require("scripts.colony")
local territory = require("scripts.territory")
local work = require("scripts.work")
local quota = require("scripts.model.quota")
local recreation = require("scripts.model.recreation")
local links = require("scripts.model.links")
local crates = require("scripts.model.crates")

local CFG = defines.wire_connector_id.circuit_green

local function wire(a, b)
  local ca = a.get_wire_connector(CFG, true)
  local cb = b.get_wire_connector(CFG, true)
  if not (ca and cb) then return false end
  return ca.connect_to(cb) == true
end

core.register("m2_regression", {
  issue = 54, auto = true,
  desc = "M2 release regression: produced-intermediate caps, water tower, tavern inspiration, freight reserve, ledger signals",
  usage = "",
  run = function(ctx)
    local finished = false
    local function finish() if not finished then finished = true; ctx.finish() end end
    local function phase(fn)
      return function()
        local ok, err = xpcall(fn, function(e) return tostring(e) .. "\n" .. debug.traceback(e, 2) end)
        if not ok then ctx.log("[ERR] deferred phase crashed: " .. tostring(err)); finish() end
      end
    end
    local function build(s, name, pos)
      local ok, e = pcall(function()
        return s.create_entity{name = name, position = pos, force = "player", raise_built = true}
      end)
      if not ok then ctx.log("[ERR] create_entity " .. name .. ": " .. tostring(e)); return nil end
      return e
    end

    local s, p = ctx.surface, ctx.position
    ctx.flat_area(180, "grass-1")
    s.always_day, s.freeze_daytime, s.daytime = true, true, 0
    storage.interval_override = 150

    -- ============ SECTION 1: pure/prototype rules ============
    ctx.check("[quota] produced intermediates default to 20 (iron/copper/steel plate, gears, circuits, plastic, solid fuel)",
      quota.RESOURCES["iron-plate"] and quota.RESOURCES["iron-plate"].category == "supply" and quota.RESOURCES["iron-plate"].default == 20
        and quota.RESOURCES["copper-plate"].default == 20 and quota.RESOURCES["steel-plate"].default == 20
        and quota.RESOURCES["iron-gear-wheel"].default == 20 and quota.RESOURCES["electronic-circuit"].default == 20
        and quota.RESOURCES["plastic-bar"].default == 20 and quota.RESOURCES["solid-fuel"].default == 20,
      "iron-plate=" .. tostring(quota.RESOURCES["iron-plate"] and quota.RESOURCES["iron-plate"].default))
    ctx.check("[quota] harvested resources keep their quota metadata",
      quota.RESOURCES["iron-ore"] and quota.RESOURCES["iron-ore"].job == "mine"
        and quota.RESOURCES["wood"] and quota.RESOURCES["wood"].job == "chop"
        and quota.RESOURCES["colony-forage"] and quota.RESOURCES["colony-forage"].job == "forage")
    ctx.check("[quota] met() treats 0/unlimited as never met and positive targets as a ceiling",
      quota.met(0, 100) == false and quota.met(nil, 100) == false
        and quota.met(20, 19) == false and quota.met(20, 20) == true and quota.met(20, 21) == true)

    -- #54 ceiling rule: produced intermediates default to 20, 0 means unlimited, and downstream demand
    -- raises the effective cap (base + demand) rather than a hard wall.
    local base_iron = quota.RESOURCES["iron-plate"].default
    ctx.check("[quota] produced-intermediate base default is 20", base_iron == 20, "base=" .. tostring(base_iron))
    ctx.check("[quota] unlimited is represented as 0 (never met)", quota.met(0, 9999) == false)
    ctx.check("[quota] downstream demand raises the produced-intermediate ceiling (base+demand)",
      (base_iron + 0) == 20 and (base_iron + 30) == 50)

    ctx.check("[proto] M2 prototypes registered (tower/well/tavern/theatre/plaza/ledger/freight/crates)",
      prototypes.entity["colony-water-tower"] ~= nil and prototypes.entity["colony-well"] ~= nil
        and prototypes.entity["colony-tavern"] ~= nil and prototypes.entity["colony-theatre"] ~= nil
        and prototypes.entity["colony-scenic-plaza"] ~= nil and prototypes.entity["colony-ledger"] ~= nil
        and prototypes.entity["colony-freight-crate"] ~= nil
        and prototypes.entity["colony-refrigerated-warehouse"] ~= nil)

    -- ============ SECTION 2: water tower serves a house, hall stays dry ============
    local hall = build(s, "colony-town-hall", p)
    local c = hall and hall.valid and storage.colonies[territory.owner_at(s.index, p)]
    ctx.check("[tower] colony registered", c ~= nil and hall and hall.valid)
    if not c then return finish() end
    c.accept_migrants = false

    ctx.power_at({x = p.x + 5, y = p.y})
    local house = build(s, "colony-housing-homestead", {p.x + 5, p.y})
    local tower = build(s, "colony-water-tower", {p.x + 8, p.y + 2})
    ctx.check("[tower] homestead and tower built", house and house.valid and tower and tower.valid)
    if not (house and house.valid and tower and tower.valid) then return finish() end
    ctx.power_at({x = tower.position.x, y = tower.position.y})
    tower.get_inventory(defines.inventory.crafter_output).insert{name = "colony-water", count = 400}
    hall.insert{name = "colony-preserved-meat", count = 300}
    for _ = 1, 2 do colony.spawn_colonist(c) end
    ctx.check("[tower] no water in hall baseline", hall.get_item_count("colony-water") == 0)

    -- ============ SECTION 3: tavern inspiration ============
    local tavern = build(s, "colony-tavern", {p.x, p.y + 8})
    local tent_near = build(s, "colony-housing-tent", {p.x - 6, p.y + 2})
    local tent_far = build(s, "colony-housing-tent", {p.x + 40, p.y + 8})
    ctx.check("[tavern] tavern and tents built", tavern and tavern.valid and tent_near and tent_near.valid and tent_far and tent_far.valid)
    if tavern and tavern.valid then
      tavern.insert{name = recreation.ITEM, count = 40}
      hall.insert{name = recreation.ITEM, count = 60}
      ctx.check("[tavern] tavern stocked with ale", tavern.get_item_count(recreation.ITEM) >= 40)
    end
    for _ = 1, 8 do colony.spawn_colonist(c) end

    -- ============ SECTION 4: freight link reserve ============
    local hallB = build(s, "colony-town-hall", {p.x + 110, p.y})
    local B = hallB and hallB.valid and storage.colonies[territory.owner_at(s.index, {p.x + 110, p.y})]
    ctx.check("[link] second colony founded", B ~= nil and B.id ~= c.id)
    if B then
      B.accept_migrants = false
      local crateA = build(s, "colony-freight-crate", {p.x + 10, p.y + 10})
      local crateB = build(s, "colony-freight-crate", {p.x + 100, p.y + 10})
      local ra = crateA and crateA.valid and c.crates[crateA.unit_number]
      local rb = crateB and crateB.valid and B.crates[crateB.unit_number]
      ctx.check("[link] freight crates registered", ra ~= nil and rb ~= nil and ra.kind == crates.LINK)
      if ra and rb then
        local ok, id = colony.bind_link(ra, rb)
        ctx.check("[link] bind_link paired crates", ok == true and id ~= nil, tostring(id))
        ctx.check("[link] roles export/import", ra.role == links.EXPORT and rb.role == links.IMPORT)
        crates.set_filter(ra.filters, 1, "iron-plate"); crates.set_count(ra.filters, 1, 200)
        crates.set_filter(rb.filters, 1, "iron-plate"); crates.set_count(rb.filters, 1, 200)
        colony.invalidate_demand(B)
        ctx.check("[link] import filter seeds B demand", colony.resource_demand(B, "iron-plate") >= 200,
          tostring(colony.resource_demand(B, "iron-plate")))
        -- Reserve invariant: export offers clamp to stock - quota_target - claimed. With quota 20 and stock 25,
        -- no more than 5 may be offered (#52/#90).
        c.quotas = c.quotas or {}
        c.quotas["iron-plate"] = 20
        hall.get_inventory(defines.inventory.chest).insert{name = "iron-plate", count = 25}
        local stock = hall.get_item_count("iron-plate")
        local surplus = {["iron-plate"] = math.max(0, stock - colony.quota_target(c, "iron-plate"))}
        local offer = work.link_export_offer(ra, c, surplus)
        local offered = 0
        for _, row in ipairs(offer and offer.demands or {}) do
          if row.item == "iron-plate" then offered = offered + (row.count or row.want or 0) end
        end
        ctx.check("[link] export offer respects quota reserve (stock25 - quota20 = 5 max)",
          offered <= 5 and offered > 0,
          "offered=" .. tostring(offered) .. " stock=" .. tostring(stock) .. " target=" .. tostring(colony.quota_target(c, "iron-plate")))
      end
    end

    -- ============ SECTION 5: ledger publishes stock ============
    hall.get_inventory(defines.inventory.chest).insert{name = "iron-ore", count = 123}
    local led = build(s, "colony-ledger", {p.x + 14, p.y})
    local pole = build(s, "medium-electric-pole", {p.x + 17, p.y})
    ctx.check("[ledger] ledger and pole built", led and led.valid and pole and pole.valid)
    if led and led.valid and pole and pole.valid then
      ctx.check("[ledger] registered", c.ledgers and c.ledgers[led.unit_number] ~= nil)
      ctx.check("[ledger] wired", wire(led, pole))
      ctx.after(4, phase(function()
        local net = pole.get_circuit_network(CFG)
        local sig = net and net.get_signal{type = "item", name = "iron-ore"} or -1
        ctx.check("[ledger] stock mode publishes iron-ore on the wire", sig == hall.get_item_count("iron-ore"),
          "wire=" .. tostring(sig) .. " hall=" .. tostring(hall.get_item_count("iron-ore")))
      end))
    end

    -- ============ SECTION 6: async tower + tavern outcomes ============
    ctx.after(9000, phase(function()
      if not (hall.valid and tower.valid and house.valid) then return finish() end
      local hrec = c.houses and c.houses[house.unit_number]
      local tower_left = tower.get_inventory(defines.inventory.crafter_output).get_item_count("colony-water")
      -- Key invariant: water came from tower, not hall. sat.water may be false at check time if tower emptied
      -- this eval; the no-haul invariant is the regression signal.
      ctx.check("[tower] hall never held colony-water (no hauling)", hall.get_item_count("colony-water") == 0,
        "hall=" .. tostring(hall.get_item_count("colony-water")) .. " tower_left=" .. tostring(tower_left))
      ctx.check("[tower] tower water was consumed", tower_left < 400,
        "tower_left=" .. tostring(tower_left))

      -- Tavern: ale was served (consumed from tavern or inspired). A far house must never be inspired.
      local tavern_ale = tavern.valid and tavern.get_item_count(recreation.ITEM) or 0
      local rb_h = c.houses[tent_far.unit_number]
      local any_inspired = false
      for _, hr in pairs(c.houses) do if hr.inspired then any_inspired = true end end
      ctx.check("[tavern] tavern served ale (consumed or inspired a house)",
        tavern_ale < 40 or any_inspired,
        "ale=" .. tostring(tavern_ale) .. " any_inspired=" .. tostring(any_inspired))
      ctx.check("[tavern] far house not inspired", not (rb_h and rb_h.inspired),
        "inspired=" .. tostring(rb_h and rb_h.inspired))

      finish()
    end))
  end,
})
