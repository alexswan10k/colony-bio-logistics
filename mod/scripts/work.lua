-- Colonist work loop (#30-#32 simplified): idle -> choose job -> walk to site -> work N ticks -> carry yield to hall.
-- Driven by on_ai_command_completed + scheduler; no per-tick polling per unit.
-- Jobs: haul (hall -> houses / tooled huts / opted-in machines, machine output -> hall),
--       forage (natural forage patches in territory), chop (tree destroyed -> wood), mine (ore depleted 1:1).
local events = require("scripts.events")
local scheduler = require("scripts.scheduler")
local territory = require("scripts.territory")
local stats = require("scripts.stats")
local work_plan = require("scripts.model.work_plan")
local housing = require("scripts.model.housing")
local labour = require("scripts.model.labour")
local alarm = require("scripts.model.alarm")
local commute = require("scripts.model.commute")
local haul_plan = require("scripts.model.haul_plan")
local sites = require("scripts.model.sites")
local farm = require("scripts.model.farm")
local forest = require("scripts.model.forest")
local mine_plan = require("scripts.model.mine_plan")
local crates = require("scripts.model.crates")
local links = require("scripts.model.links")
local compost = require("scripts.model.compost")
local turret_model = require("scripts.model.turret")
local garrison = require("scripts.model.garrison")
local hunting = require("scripts.model.hunting")
local wildlife = require("scripts.wildlife")
local fishing = require("scripts.model.fishing")
local preserve = require("scripts.model.preserve")
local gleba = require("scripts.model.gleba")
local planet = require("scripts.planet")
local cans = require("scripts.model.cans")
local kitchen = require("scripts.model.kitchen")
local toolsmith = require("scripts.model.toolsmith")
local workshop = require("scripts.model.workshop")
local yields = require("scripts.model.yields")
local salt = require("scripts.model.salt")
local well = require("scripts.model.well")
local construct = require("scripts.model.construct")
local science = require("scripts.model.science")
local illness = require("scripts.model.illness")
local headcount = require("scripts.model.headcount")
local quota = require("scripts.model.quota")
local motor = require("scripts.model.motor")
local trailer = require("scripts.model.trailer")
local recreation = require("scripts.model.recreation")
local inspiration = require("scripts.model.inspiration")
local jobs = require("scripts.model.jobs")
local material_priority = require("scripts.model.material_priority")
local needs = require("scripts.model.needs")
local gear = require("scripts.model.gear")
local enviro = require("scripts.model.enviro")
local eva = require("scripts.model.eva")
local armory = require("scripts.armory")
local M = {}
local colony_mod   -- injected by scripts.colony via M.bind
function M.bind(c) colony_mod = c end
local militia_mod   -- injected by scripts.colony via M.bind_militia (M3 militia, #55)
function M.bind_militia(m) militia_mod = m end

M.WORK_TICKS = yields.WORK_TICKS
-- Tools the Toolsmith has made since the game started. A diagnostic for the spikes, not game state: it is not saved.
M.tools_made = 0
M.cans_made = 0
M.RETRY_TICKS = 300
M.SMALL_TOWN = 8           -- below this many colonists a harvester also checks for waiting deliveries
M.HAUL_SWITCH_MIN = 4      -- items: a harvester only leaves a productive post for a haul worth the walk
M.RETRY_BACKOFF_MAX = 4     -- an idle colonist that keeps finding nothing waits up to this many retry periods (#22)
M.RETRY_BACKOFF_POP = 100   -- ...but only in big towns: one extra retry period per this many colonists
M.WAKE_LIMIT = 8            -- idle colonists a routine wake looks at; the rest keep their retry timer (#22)
M.WAKE_LIMIT_EVAL = 16      -- ...and how many the periodic evaluation nudges; the retry timer is the guarantee
M.YIELD = {forage = yields.FORAGE, chop = yields.CHOP}
M.MINE_PER_TRIP = yields.MINE_PER_TRIP   -- each unit becomes exactly one item (design §4.2)
M.MINE_POLLUTION = 2        -- pollution per mining trip: colony industry still feeds the biters
M.CARRY_CAP = yields.CARRY_CAP
M.PLANT_REACH = 1.6          -- a forester plants from here (tiles): clear of the sapling, still "at" the hole (#97)
M.ORES = mine_plan.ORES   -- every ore a Miner's Hut can be pointed at
M.LABELS = {forage = "forager", chop = "woodcutter", mine = "miner", farm = "farmer", forest = "forester",
  hunt = "hunter", fish = "fisher", preserve = "preserver", haul = "hauler", construct = "builder",
  research = "scholar", heal = "doctor", guard = "guard", militia = "militia"}

local function key(e) return e.surface.index .. ":" .. e.position.x .. "," .. e.position.y end
-- A planting spot has no entity to key on, so the lattice position is its identity (#97). Two foresters never
-- claim the same hole in the ground.
local function plant_key(spot) return "plant:" .. spot.x .. "," .. spot.y end

-- How close a harvester stands to its site: right at the edge of the thing being worked, not somewhere near it.
-- The radius is measured from the entity's centre, so it must clear the collision box or the command never
-- completes (and the colonist gets stuck). A 2x2 rock needs ~1.5, a tree ~1.
local function site_radius(site)
  local proto = (site.type == "entity-ghost" and site.ghost_prototype)
    or (prototypes and prototypes.entity and prototypes.entity[site.name])
  local box = proto and (proto.collision_box or proto.selection_box)
  local half = 0.5
  if box then
    half = math.max(math.abs(box.left_top.x), math.abs(box.right_bottom.x),
      math.abs(box.left_top.y), math.abs(box.right_bottom.y))
  end
  return half + 0.45
end

function M.job_counts(colony)
  local counts = {}
  for un, c in pairs(colony.colonists or {}) do
    local st = storage.unit_state[un]
    if c.valid and st and st.job and st.job ~= "child" then counts[st.job] = (counts[st.job] or 0) + 1 end
  end
  return counts
end
local job_counts = M.job_counts

-- Floating job label above each colonist (makes the colony legible).
-- The entity behind a unit number: a colonist, or a truck a hauler is driving (#60).
local function unit_entity(colony, un)
  local e = colony.colonists[un]
  if e then return e end
  local t = storage.trucks and storage.trucks[un]
  return t and t.entity
end

local function set_label(e, text, always)
  local want = always and "always" or "alt"
  local rec = storage.unit_labels[e.unit_number]
  if rec then
    local obj = type(rec) == "table" and rec.obj or rec   -- tolerate pre-schema-28 bare render objects
    if obj and obj.valid and (type(rec) == "table" and rec.mode == want or type(rec) ~= "table") then
      obj.text = text
      return
    end
    if obj and obj.valid then obj.destroy() end
    storage.unit_labels[e.unit_number] = nil
  end
  storage.unit_labels[e.unit_number] = {mode = want, obj = rendering.draw_text{text = text, surface = e.surface, target = {entity = e, offset = {0, -1.4}},
    color = {1, 1, 1}, scale = 0.7, alignment = "center", only_in_alt_mode = not always}}
end
M.set_label = set_label

local function clear_label(un)
  local rec = storage.unit_labels and storage.unit_labels[un]
  if rec then
    local obj = type(rec) == "table" and rec.obj or rec
    if obj and obj.valid then obj.destroy() end
    storage.unit_labels[un] = nil
  end
end
M.clear_label = clear_label

local function popup(surface, pos, text)
  rendering.draw_text{text = text, surface = surface, target = pos, color = {0.8, 1, 0.8},
    scale = 0.8, time_to_live = 90, alignment = "center"}
end

-- A standable spot right next to a building: units cannot stand inside them. The old sleep command aimed at
-- the house's centre from 3.5 tiles away, so it completed instantly and colonists bedded down in a field.
local function door_point(surface, house)
  if not (house and house.valid) then return nil end
  local p = surface.find_non_colliding_position("colony-colonist", house.position, 4, 0.3)
  return p or house.position
end
M.door_point = door_point

local function clear_carry_sprite(un)
  local sprites = storage.carry_sprites
  local cur = sprites and sprites[un]
  if cur then
    if cur.obj and cur.obj.valid then cur.obj.destroy() end
    sprites[un] = nil
  end
end

-- Is this colonist a child? Children (#88) are never assigned jobs; they stay at the house and grow up.
local function is_child(un)
  local rec = storage.age and storage.age[un]
  return rec ~= nil and rec.stage == "child"
end

-- A ring that lives exactly as long as the work: you can see WHICH tree/patch/ore tile is being worked.
local function work_ring(e, pos, radius)
  rendering.draw_circle{surface = e.surface, target = pos, radius = radius or 0.9, color = {1, 0.85, 0.3, 0.8},
    width = 3, filled = false, time_to_live = M.WORK_TICKS}
end

local function item_name(item)
  if item and prototypes.item[item] then return {"item-name." .. item} end
  return item or "?"
end

-- Contents of a colony building's chest as item -> count (nil when it is empty or has no chest). Declared up
-- here because Lua locals only exist after their definition: `hut_offer` (below) needs it.
-- For lab entities (Town Archive, University), inspects defines.inventory.lab_input (#42).
local function chest_contents(entity)
  local inv = entity.type == "lab"
    and entity.get_inventory(defines.inventory.lab_input)
    or entity.get_inventory(defines.inventory.chest)
  if not (inv and not inv.is_empty()) then return nil end
  local out = {}
  for _, item in ipairs(inv.get_contents()) do out[item.name] = item.count end
  return out
end

-- Worst spoil_percent of each spoiling stack in a hut chest (#70). `chest_contents` only has counts, but the
-- colony's Lua Smokehouse never runs an engine recipe, so this read is the only thing that stops a 99%-spoiled
-- fruit being turned into fresh jam by a bare Lua `insert`. Bounded by the chest's slot count and only called
-- when a Smokehouse is checked for work / finishes a trip (never per tick).
local function chest_freshness(entity)
  local inv = entity.type == "lab"
    and entity.get_inventory(defines.inventory.lab_input)
    or entity.get_inventory(defines.inventory.chest)
  if not (inv and not inv.is_empty()) then return nil end
  local out = {}
  for i = 1, #inv do
    local st = inv[i]
    if st.valid_for_read and st.spoil_tick > 0 then
      local pct = st.spoil_percent
      if pct > (out[st.name] or 0) then out[st.name] = pct end
    end
  end
  return out
end

-- A Forester's Hut plants with wood out of its own chest (model/forest.lua, #97): without it the hut has
-- nothing to plant *with*, so it closes its slots and its status line reports a supply problem rather than a
-- missing site. Declared up here because `job_slots` asks before `find_site` does.
local function forest_ready(h)
  return ((chest_contents(h.entity) or {}).wood or 0) >= forest.SAPLING_COST
end

local function update_lab_status(entity, workers, capacity)
  if not (entity and entity.valid and entity.type == "lab") then return end
  if workers > 0 then
    entity.custom_status = {
      diode = defines.entity_status_diode.green,
      label = {"colony-gui-hut.lab-staffed", workers, capacity}
    }
  else
    entity.custom_status = {
      diode = defines.entity_status_diode.red,
      label = {"colony-gui-hut.lab-unstaffed"}
    }
  end
end
M.update_lab_status = update_lab_status

-- One completed trip = one use of the hut's tool. Shared by `work.finish` (harvest) and the hunter, which
-- completes its trip the moment the animal dies rather than after a work animation.
-- Steel ladders (#95): wear threshold follows the best tool present (steel 45, tier-1 30), and a mixed
-- hut consumes its tier-1 first so a steel upgrade sticks instead of being spent immediately.
local function use_tool(hut, specific)
  local def = hut and hut.entity and hut.entity.valid and labour.HUTS[hut.entity.name]
  if not (def and (def.tools or def.tool)) then return end
  local steel_ladder = def.tools and (def.job == "chop" or def.job == "mine" or def.job == "farm") or false
  local in_service = specific
  if not in_service and def.tools and steel_ladder then
    local counts = {}
    for _, t in ipairs(def.tools) do counts[t] = hut.entity.get_item_count(t) end
    in_service = labour.best_tool(counts, def.tools) or def.tool
  elseif not in_service then
    in_service = def.tool
  end
  local broke
  hut.wear, broke = labour.wear(hut.wear or 0, in_service)
  if broke then
    local tool_item = specific
    if not tool_item then
      if steel_ladder then
        local counts = {}
        for _, t in ipairs(def.tools) do counts[t] = hut.entity.get_item_count(t) end
        tool_item = labour.worst_tool(counts, def.tools) or def.tool
      else
        tool_item = def.tool
        if def.tools then
          for _, t in ipairs(def.tools) do
            if hut.entity.get_item_count(t) > 0 then tool_item = t; break end
          end
        end
      end
    end
    if tool_item and hut.entity.remove_item{name = tool_item, count = 1} > 0 then
      hut.tool_cache, hut.tool_tick = nil, nil   -- tool left the hut: force a fresh count (#54)
      local colony = hut.colony_id and storage.colonies and storage.colonies[hut.colony_id]
      if colony then stats.consumed(colony, tool_item, 1) end
      popup(hut.entity.surface, hut.entity.position, {"", "Tool broke: ", item_name(tool_item)})
    end
  end
end

local function hut_weapon(hut)
  local inv = hut and hut.entity and hut.entity.valid and (
    hut.entity.type == "lab" and hut.entity.get_inventory(defines.inventory.lab_input)
    or hut.entity.get_inventory(defines.inventory.chest)
  )
  if not inv then return nil end
  local counts = {}
  for _, c in ipairs(inv.get_contents()) do counts[c.name] = c.count end
  return garrison.arm(counts)
end

local function use_weapon(hut)
  local inv = hut and hut.entity and hut.entity.valid and hut.entity.get_inventory(defines.inventory.chest)
  if not inv then return use_tool(hut) end
  local counts = {}
  for _, c in ipairs(inv.get_contents()) do counts[c.name] = c.count end
  local mode, weapon, ammo = garrison.arm(counts)
  if mode == "gun" then
    -- A gun spends a magazine every ten completed engagements; a rifle is hitscan and wears like a tool.
    if ammo then
      hut.ammo_count = (hut.ammo_count or 0) + 1
      if hut.ammo_count >= 10 then
        hut.ammo_count = 0
        if inv.get_item_count("piercing-rounds-magazine") > 0 then
          inv.remove_item{name = "piercing-rounds-magazine", count = 1}
        elseif inv.get_item_count("firearm-magazine") > 0 then
          inv.remove_item{name = "firearm-magazine", count = 1}
        end
      end
    end
    if weapon == "colony-rifle" then use_tool(hut, "colony-rifle") end
  elseif mode == "bow" then
    if inv.get_item_count("colony-arrow") > 0 then
      inv.remove_item{name = "colony-arrow", count = 1}
    end
    use_tool(hut, "colony-bow")
  end
end

-- Labour buildings -------------------------------------------------------------------------------
local function hut_list(colony)
  local ids = {}
  for un, h in pairs(colony.huts) do if h.entity.valid then ids[#ids + 1] = un else colony.huts[un] = nil end end
  table.sort(ids)
  local out = {}
  for _, un in ipairs(ids) do out[#out + 1] = colony.huts[un] end
  return out
end

-- Machine index (#75) ------------------------------------------------------------------------------
-- find_haul_task used to walk every opted-in machine on every assignment and read its output inventory.
-- At 2000 machines that was ~3.9 of the ~5 ms/tick the #39 benchmark measured, and nearly all of it was
-- spent asking machines that had nothing to give. Machines are now swept in slices on a timer and the
-- sweep records `has_output`; assignment only visits machines with a request or with output.
M.MACHINE_SWEEP_TICKS = 30
M.MACHINE_SWEEP_SHARE = 10   -- 1/N of the registry per sweep, so each machine is checked every 300 ticks
M.MACHINE_OFFERS_PER_ASSIGN = 16   -- machines considered per trip; the cursor rotates through all of them

-- Sorted unit numbers plus the two working sets, rebuilt only when the registry changes (or a sweep
-- flips has_output). Everything downstream iterates the cached arrays, so the cost is per change rather
-- than per assignment. Returned tables are read-only for callers.
local function machine_ids(colony)
  if colony.machine_ids_cache and not colony.machine_dirty then return colony.machine_ids_cache end
  local ids = {}
  for un, m in pairs(colony.machines) do
    if m.entity.valid and m.entity.type ~= "entity-ghost" then ids[#ids + 1] = un else colony.machines[un] = nil end
  end
  table.sort(ids)
  local demand, output, damaged = {}, {}, {}
  for _, un in ipairs(ids) do
    local m = colony.machines[un]
    if m.enabled then
      if m.need and #m.need > 0 then demand[#demand + 1] = m end   -- refreshed by the sweep
      if m.has_output then output[#output + 1] = m end
      if m.damaged then damaged[#damaged + 1] = m end
    end
  end
  colony.machine_ids_cache, colony.machine_demand, colony.machine_output = ids, demand, output
  colony.machine_damaged = damaged
  colony.machine_dirty = false
  return ids
end

local function worker_count(h)
  local n = 0
  for _ in pairs(h.workers) do n = n + 1 end
  return n
end

M.HUT_TOOL_TTL = 20           -- ticks a hut's tool count may be reused (#54 bench: hut_info reads inventory per hut per assignment)

function M.hut_info(h)
  local def = labour.HUTS[h.entity.name]
  -- A hut with no `tool` is gated by its inputs instead (#81): report its capacity as the allowance, and let
  -- the job itself refuse to start when there is nothing to work on.
  local tools
  if def.tools then
    if h.tool_cache ~= nil and game.tick - (h.tool_tick or -1e9) < M.HUT_TOOL_TTL then
      tools = h.tool_cache
    else
      tools = 0
      for _, t in ipairs(def.tools) do
        tools = tools + (h.entity.valid and h.entity.get_item_count(t) or 0)
      end
      h.tool_cache, h.tool_tick = tools, game.tick
    end
  elseif def.tool then
    if h.tool_cache ~= nil and game.tick - (h.tool_tick or -1e9) < M.HUT_TOOL_TTL then
      tools = h.tool_cache
    else
      tools = h.entity.valid and h.entity.get_item_count(def.tool) or 0
      h.tool_cache, h.tool_tick = tools, game.tick
    end
  else
    tools = def.capacity
  end
  return def, tools, labour.allowed(def.capacity, tools, h.limit), worker_count(h)
end

-- Construction (#37) ------------------------------------------------------------------------------
-- Ghosts and damage are not event-delivered (a player blueprint does not fire on_built_entity), so on a
-- timer each colony re-scans its own claimed area once and keeps a small registry. Assignment then reads
-- the registry instead of scanning the surface per trip.
local function sorted_keys(t)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys)
  return keys
end

local function construct_open(colony)
  local ghosts, repairs = 0, 0
  for _, k in ipairs(sorted_keys(colony.ghosts or {})) do
    local g = colony.ghosts[k]
    if g.valid then
      if not colony.claimed[k] and (colony.ghost_blocked[k] or 0) <= game.tick then
        ghosts = ghosts + 1
      end
    else colony.ghosts[k] = nil end
  end
  for _, k in ipairs(sorted_keys(colony.repairs or {})) do
    local t = colony.repairs[k]
    if t.valid and construct.needs_repair(t.health, t.max_health) then
      if not colony.claimed[k] then repairs = repairs + 1 end
    else colony.repairs[k] = nil end
  end
  return ghosts + repairs
end

local function colony_area(colony)
  local hall = colony.hall
  if not (hall and hall.valid) then return nil end
  -- Every territory emitter (core, domes, towers) contributes its own circle. With no domes this is the
  -- hall + towers box exactly as before; a dome-founded colony gets its 64-tile circle in the scan bounds.
  local emitters = territory.emitters(colony)
  local minx, miny = math.huge, math.huge
  local maxx, maxy = -math.huge, -math.huge
  for _, e in ipairs(emitters) do
    local p, r = e.entity.position, e.radius
    minx = math.min(minx, p.x - r)
    miny = math.min(miny, p.y - r)
    maxx = math.max(maxx, p.x + r)
    maxy = math.max(maxy, p.y + r)
  end
  if minx == math.huge then return nil end
  return {{minx, miny}, {maxx, maxy}}
end

-- Damaged things the colony owns. Bounded: it reads its own registries, never the whole surface.
local function repair_candidates(colony)
  local out = {}
  local function add(e)
    if e and e.valid and construct.needs_repair(e.health, e.max_health) then out[#out + 1] = e end
  end
  add(colony.hall)
  for _, h in ipairs(colony_mod.house_list(colony)) do add(h.entity) end
  for _, h in ipairs(hut_list(colony)) do add(h.entity) end
  machine_ids(colony)   -- refreshes machine_damaged if the registry changed
  for _, m in ipairs(colony.machine_damaged or {}) do add(m.entity) end
  for _, c in ipairs(colony_mod.crate_list(colony)) do add(c.entity) end
  for _, t in pairs(colony.towers or {}) do add(t) end
  for _, p in pairs(colony.plots or {}) do add(p.entity) end
  return out
end

local function construct_scan(colony)
  colony.ghosts, colony.repairs = {}, {}
  local hall = colony.hall
  local area = colony_area(colony)
  if not (hall and hall.valid and area) then return 0, 0 end
  local ghosts = 0
  for _, g in ipairs(hall.surface.find_entities_filtered{type = "entity-ghost", area = area, force = hall.force}) do
    if g.valid and #construct.cost(g.ghost_prototype.items_to_place_this) > 0
      and territory.owner_at(colony.surface_index, g.position) == colony.id then
      colony.ghosts[key(g)] = g
      ghosts = ghosts + 1
    end
  end
  local repairs = 0
  for _, e in ipairs(repair_candidates(colony)) do
    colony.repairs[key(e)] = e
    repairs = repairs + 1
  end

  -- Resynchronize claimed keys: only retain claims for living colonists that actively hold that site_key
  local active_claims = {}
  for un, c in pairs(colony.colonists or {}) do
    local st = storage.unit_state and storage.unit_state[un]
    if c.valid and st and st.site_key then
      active_claims[st.site_key] = true
    end
  end
  colony.claimed = active_claims

  -- Prune expired ghost_blocked entries
  if colony.ghost_blocked then
    for k, blocked_until in pairs(colony.ghost_blocked) do
      if blocked_until <= game.tick then colony.ghost_blocked[k] = nil end
    end
  end

  return ghosts, repairs
end

-- `limit` caps how many colonists this call assigns (see `needs.wake_batch`, #22): a routine wake - a trip
-- finishing - passes M.WAKE_LIMIT and rotates, a structural one (a hut, a quota, a priority) passes nothing and
-- still wakes the whole town at once.
local function wake_idle_colonists(colony, skip_un, limit)
  if not colony then return end
  -- Sorted, not pairs(): which colonist wins a scarce slot must not depend on hash order, or two peers running
  -- the same inputs can staff different huts (#54 MP).
  -- `skip_un` is the colonist that just finished a trip and is about to be assigned by its caller: assigning it
  -- twice ran the whole job matrix twice and scheduled two `work.retry` timers for one idle colonist.
  local keys = sorted_keys(colony.colonists or {})
  local first, count, next_cursor = needs.wake_batch(#keys, colony.wake_cursor, limit)
  if count == 0 then return end
  colony.wake_cursor = next_cursor
  for i = 0, count - 1 do
    local un = keys[(first - 1 + i) % #keys + 1]
    local c = colony.colonists[un]
    local st = storage.unit_state and storage.unit_state[un]
    if un ~= skip_un and c.valid and st and st.state == "idle" then
      st.misses = 0
      M.assign(colony, un)
    end
  end
end
M.wake_idle_colonists = wake_idle_colonists

scheduler.register("construct.scan", function(d)
  local colony = storage.colonies[d.colony_id]
  if not (colony and colony.hall and colony.hall.valid) then return end
  local ghosts, repairs = construct_scan(colony)
  if ghosts > 0 or repairs > 0 then wake_idle_colonists(colony) end
  scheduler.after(construct.SCAN_TICKS, "construct.scan", {colony_id = colony.id})
end)

local function hut_resources(h)
  if h.job == "mine" then
    return mine_plan.order(h.ores)
  elseif h.job == "chop" then
    return {"wood"}
  elseif h.job == "forage" then
    return {"colony-forage"}
  elseif h.job == "hunt" then
    return {"colony-meat"}
  elseif h.job == "fish" then
    return {"colony-fish"}
  elseif h.job == "farm" then
    return {"colony-produce"}
  elseif h.job == "forest" then
    return {"wood"}       -- the same wood a woodcutter is after: a town at its wood limit does not plant either
  end
  return nil
end

local function hut_quota_met(colony, h)
  -- Single-resource huts can memoise which resource closed them (quota_item); a miner works up to four
  -- ores, so one met ore (e.g. coal) must never close a hut whose iron is still wanted. Skip the memo
  -- for mine and always recompute the full set, clearing any stale coal memo.
  if h.job ~= "mine" and h.quota_item then
    if colony_mod.quota_met(colony, h.quota_item) then
      return true, h.quota_item
    else
      h.quota_item = nil
      h.quota_met = nil
    end
  end
  local res = hut_resources(h)
  if not res then return false, nil end
  if h.job == "mine" then
    local ranks = mine_plan.effective(h.ores)
    local any_active = false
    local all_met = true
    local last_item = nil
    for _, ore in ipairs(sorted_keys(ranks)) do
      local rank = ranks[ore]
      if rank > 0 then
        any_active = true
        if colony_mod.quota_met(colony, ore) then
          last_item = ore
        else
          all_met = false
        end
      end
    end
    if any_active and not all_met then
      h.quota_item = nil
      h.quota_met = nil
      return false, nil
    end
    if any_active and all_met and last_item then return true, last_item end
    return false, nil
  end
  local last_item = nil
  for _, item in ipairs(res) do
    if colony_mod.quota_met(colony, item) then
      last_item = item
    else
      return false, nil
    end
  end
  return true, last_item
end
M.hut_resources = hut_resources
M.hut_quota_met = hut_quota_met

-- Toolsmith (model/toolsmith.lua) -----------------------------------------------------------------------
-- Any built Toolsmith of the colony, or nil. Only its presence matters to the rest of the town.
function M.toolsmith_of(colony)
  for _, h in pairs(colony.huts) do
    if h.entity.valid and h.entity.name == toolsmith.NAME then return h end
  end
  return nil
end

-- The tools the colony wants made right now, in order: what huts are short of, then one spare of each tool a built
-- hut uses. Built from the same gap list the GUI shows (colony_mod.tool_gaps).
local function toolsmith_wanted(colony)
  local gap_tools, built, seen = {}, {}, {}
  for _, g in ipairs(colony_mod.tool_gaps(colony)) do gap_tools[#gap_tools + 1] = g.tool end
  for _, h in pairs(colony.huts) do
    local def = h.entity.valid and labour.HUTS[h.entity.name]
    -- A hut the player has deliberately unmanned (limit 0) does not want a spare tool: without this a
    -- limit-0 Watchtower would have the Toolsmith crafting rifles out of the town's iron (#56).
    if def and (def.tool or def.tools) and (h.limit or def.capacity) > 0 then
      local used = {}
      if def.tool then used[#used + 1] = def.tool end
      for _, t in ipairs(def.tools or {}) do
        if workshop.RECIPES[t] then used[#used + 1] = t end   -- pistols/SMGs have no colony recipe
      end
      for _, tool in ipairs(used) do
        if not seen[tool] then seen[tool] = true; built[#built + 1] = tool end
      end
    end
  end
  table.sort(built)   -- pairs order is not stable
  -- Ingredients already hauled into a Toolsmith (and tools made but not yet carried home) count as stock:
  -- otherwise the hall runs dry of iron the moment it is delivered and the Toolsmith idles on a full chest.
  local stock = {}
  for item, n in pairs(colony_mod.stock_table(colony)) do stock[item] = n end   -- a copy: stock_table is cached
  for _, h in pairs(colony.huts) do
    if h.entity.valid and h.entity.name == toolsmith.NAME then
      for item, n in pairs(chest_contents(h.entity) or {}) do stock[item] = (stock[item] or 0) + n end
    end
  end
  -- Effective quota targets, not just the player's per-colony overrides: arrows have a default quota of 20
  -- and the Toolsmith used to ignore it, so a hunting lodge ran dry while a stack of wood sat beside the
  -- workbench.
  local targets = {}
  for item in pairs(quota.RESOURCES) do
    local t = colony_mod.base_quota_target(colony, item)
    if t > 0 then targets[item] = t end
  end
  return toolsmith.wanted(gap_tools, built, stock, targets)
end

M.toolsmith_wanted = toolsmith_wanted

-- Which tool this Toolsmith makes next, and its recipe, or nil. Only recipes the force has researched count.
local function toolsmith_pick(colony, hut)
  local wanted = toolsmith_wanted(colony)
  if #wanted == 0 then return nil end
  local recipes, unlocked = hut.entity.force.recipes, {}
  for _, tool in ipairs(wanted) do
    if recipes[tool] and recipes[tool].enabled then unlocked[tool] = true end
  end
  return toolsmith.pick(wanted, chest_contents(hut.entity) or {}, unlocked)
end

-- A hut short of `tool` with none in colony stock: what the colony's Toolsmith means for it, as
-- toolsmith.gap returns it ("craft", "making", or "short", item, n).
function M.tool_gap(colony, tool)
  local force = colony and colony.hall and colony.hall.valid and colony.hall.force
  local recipes = force and force.recipes
  local recipe = recipes and recipes[tool]
  return toolsmith.gap{toolsmith = M.toolsmith_of(colony) ~= nil, unlocked = recipe ~= nil and recipe.enabled == true,
    missing = workshop.missing(tool, colony_mod.stock_table(colony))}
end

-- The inputs the generic Smokehouse branch sees: counts, worst-stack freshness, and whether Gleba Cuisine
-- is researched on the hut's own force. Both the readiness check and the work completion use this, so a hut
-- with only over-ripe fruit (or with the tech missing) closes its slots and reports missing inputs instead of
-- sending a colonist on a trip that cannot produce anything (#70).
local function preserve_inputs(hut)
  local force = hut.entity.force
  local tech = force and force.technologies and force.technologies[gleba.TECH]
  return chest_contents(hut.entity) or {}, chest_freshness(hut.entity), tech ~= nil and tech.researched == true
end

-- A supply-gated preserve hut (Smokehouse, Kitchen, Toolsmith) can work only while it holds what it works on. Used
-- by the job slots (so the chooser never sends a colonist to a hut with nothing to do) and by the site check.
-- Returns the tool to make for a Toolsmith, or a truthy value for the others.
local function preserve_ready(colony, hut)
  if hut.entity.name == toolsmith.NAME then return toolsmith_pick(colony, hut) end
  if hut.entity.name == "colony-kitchen" then return kitchen.recipe(chest_contents(hut.entity) or {}) end
  if hut.entity.name == "colony-cannery" then return cans.recipe(chest_contents(hut.entity) or {}) end
  return preserve.recipe(preserve_inputs(hut))
end

-- Shared readiness check for GUI and status feedback (#81, #97, #42): matches what job_slots / find_site
-- actually enforce, so partial inputs (e.g. salt without meat in a Smokehouse) still report missing inputs.
function M.hut_inputs_missing(colony, h)
  if not (colony and h and h.entity and h.entity.valid) then return false end
  if h.job == "forest" then return not forest_ready(h) end
  if h.job == "preserve" then return not preserve_ready(colony, h) end
  if h.job == "research" then
    local inv = h.entity.type == "lab" and h.entity.get_inventory(defines.inventory.lab_input)
      or h.entity.get_inventory(defines.inventory.chest)
    if not inv then return true end
    for _, p in ipairs(science.packs_for(h.entity.name) or {}) do
      if inv.get_item_count(p) > 0 then return false end
    end
    return true
  end
  return false
end

-- Shared inflight / hall stock summary across all weapon or steel-tier options on a hut (#95, #56).
function M.hut_tool_availability(h, stock)
  local def = h and h.entity and h.entity.valid and labour.HUTS[h.entity.name]
  if not (def and (def.tool or def.tools)) then return 0, 0, nil end
  local tools = def.tools or {def.tool}
  local inflight, hall_stock, best_hall = 0, 0, nil
  for _, t in ipairs(tools) do
    inflight = inflight + ((h.inflight and h.inflight[t]) or 0)
    local cnt = (stock and stock[t]) or 0
    if cnt > 0 then
      hall_stock = hall_stock + cnt
      if not best_hall then best_hall = t end
    end
  end
  return inflight, hall_stock, best_hall or def.tool
end

local function job_slots(colony)
  local list = {}
  local active = {}
  for _, h in ipairs(hut_list(colony)) do
    local _, _, allowed, workers = M.hut_info(h)
    if hut_quota_met(colony, h) then allowed = 0 end
    if (colony.no_site[h.entity.unit_number] or 0) > game.tick then allowed = 0 end
    -- A supply-gated hut is a slot only while it can work: otherwise a colonist is sent to it, finds no site and idles.
    if h.job == "preserve" and not preserve_ready(colony, h) then allowed = 0 end
    if h.job == "forest" and not forest_ready(h) then allowed = 0 end   -- nothing to plant with (#97)
    if allowed > 0 then active[h.job] = (active[h.job] or 0) + 1 end
    list[#list + 1] = {id = h.entity.unit_number, job = h.job, allowed = allowed, workers = workers, hut = h}
  end
  local slots = labour.free_slots(list)
  local capacity = labour.capacity_by_job(list)
  -- Construction has no hut: construct_open already counts unclaimed ghosts + needed repairs.
  local open_construct = construct_open(colony)
  local active_builders = (job_counts(colony).construct or 0)
  capacity.construct = open_construct + active_builders
  slots.construct = open_construct
  return slots, capacity, list, active
end
M.job_slots = job_slots

-- Identify harvest jobs whose resources are missing in the colony (#84, priority tuning).
-- Completely empty resources (stock == 0) take strict precedence; otherwise jobs below target quota.
-- The rules live in `model/needs.lua`; this only hands it the colony's stock and quota accessors.
local HARVEST_JOB = {}
for _, j in ipairs(work_plan.HARVEST) do HARVEST_JOB[j] = true end
local FOOD_JOB = {}
for _, j in ipairs(work_plan.FOOD) do FOOD_JOB[j] = true end
-- Jobs whose *site* is exclusively theirs, so `colony.claimed[site_key]` means "another colonist is working this
-- exact thing". Mine is shared (an ore tile feeds any miner) and preserve/fish/research/heal/guard work at their
-- own hut, which must stay repairable while someone is inside: claiming a hut's own position used to hide a
-- damaged hut from builders for as long as its worker stood there.
local CLAIM_JOB = {chop = true, forage = true, farm = true, forest = true, construct = true, hunt = true}

local function colony_missing_jobs(colony)
  return needs.missing(colony, colony_mod)
end
M.colony_missing_jobs = colony_missing_jobs

-- Each harvest job's products, so a colony-wide material rank can be resolved to the role that makes it.
local JOB_ITEMS = needs.JOB_ITEMS
M.JOB_ITEMS = JOB_ITEMS

-- The ranked missing-jobs list (#91): the same missing set as `colony_missing_jobs`, decorated with each
-- job's best material rank and the demand standing behind that material, best first (rank 1 = most
-- wanted, then bigger demand, then HARVEST order). work_plan.choose consumes this list, so iron goes
-- before copper before everything else, while the unstaffed-first-worker guarantees stay intact.
local function colony_missing_list(colony)
  return needs.ranked(colony_missing_jobs(colony), work_plan.HARVEST,
    colony and colony.ratings, colony_mod.demand_table(colony))
end
M.colony_missing_list = colony_missing_list

-- Sites ------------------------------------------------------------------------------------------
local function dist2(a, b) local dx, dy = a.x - b.x, a.y - b.y; return dx * dx + dy * dy end

-- Nearest valid site; within the same distance band the site nearest the colonist's house wins (#93).
-- Rules live in `model/sites.lua`; this only supplies the validity predicate.
local function nearest(list, pos, accept, home)
  return sites.best(list, pos, accept, home)
end

-- Rocks (rock-huge, rock-big, sand-rock-big...) are `simple-entity`s, not resource patches, but mining one gives
-- stone (and coal), so a Miner's Hut works them too. A rock is a one-off site: the colonist brings back its whole
-- average yield of the wanted ore and the rock is gone. Yields come from the prototype, which never changes at
-- runtime, so the cache is rebuilt identically on load.
local rock_yields = {}
local function rock_yield(e, ore)
  local y = rock_yields[e.name]
  if not y then
    y = {}
    local props = e.prototype.mineable_properties
    if props and props.minable then
      for _, p in ipairs(props.products or {}) do
        if p.type == "item" then
          local amt = p.amount or (((p.amount_min or 0) + (p.amount_max or 0)) / 2)
          y[p.name] = (y[p.name] or 0) + math.floor(amt * (p.probability or 1))
        end
      end
    end
    rock_yields[e.name] = y
  end
  return y[ore] or 0
end

local function find_rocks(s, base, radius, ore)
  local out = {}
  for _, r in ipairs(s.find_entities_filtered{position = base, radius = radius, type = "simple-entity"}) do
    if r.valid and r.name:find("rock", 1, true) and rock_yield(r, ore) > 0 then out[#out + 1] = r end
  end
  return out
end

-- A hut may work anything in its own radius that is not another colony's land. The radius is centred on a
-- hut that was itself built inside the colony, so a resource a few tiles past the drawn border is still
-- fair game: the old strict "owner == this colony" test made border huts look permanently empty.
local function harvestable(colony, t)
  local owner = territory.owner_at(colony.surface_index, t.position)
  return owner == nil or owner == colony.id
end

-- Downstream pull on this ore: the demand table includes the #90 propagation, so an ore the pack chain
-- wants counts here too, not just ore a furnace asks for line-by-line (#91).
local function colony_ore_demand(colony, ore)
  local stock = colony_mod.stock_count(colony, ore)
  return math.max(0, (colony_mod.resource_demand(colony, ore) or 0) - stock)
end

-- Ore groups for a hut, the same shape `mine_plan.by_rank` returns (groups of ores sharing a rank,
-- lowest rank first), but with the colony material rank supplying any rank the hut itself has not set
-- (#91), so a town that cares about iron starts on iron without the player clicking every hut.
-- Ranks can exceed `mine_plan.MAX_RANK` (a worst-ranked colony ore is 5, a disabled one 6), so grouping
-- is by value rather than going through `by_rank`, which only knows ranks 1..4.
local function eff_ore_groups(colony, hut)
  local by = {}
  for _, ore in ipairs(mine_plan.ORES) do
    local r = hut.ores and hut.ores[ore]
    if r == nil then r = material_priority.mine_rank(colony and colony.ratings, ore) end
    if r == nil then r = mine_plan.DEFAULT end
    if r > 0 then
      if not by[r] then by[r] = {rank = r, ores = {}} end
      by[r].ores[#by[r].ores + 1] = ore
    end
  end
  local keys = {}
  for r in pairs(by) do keys[#keys + 1] = r end
  table.sort(keys)
  local groups = {}
  for _, r in ipairs(keys) do groups[#groups + 1] = by[r] end
  return groups
end

-- Forester's Hut (#97) -----------------------------------------------------------------------------------
-- Replanting is what stops chopping from being a one-way drain on the colony's own territory. The rules
-- (lattice, soil, spacing to a standing tree) are pure and live in model/forest.lua; this supplies the three
-- facts only the world knows: the land, the tile, and whether the engine would let a tree stand there.
local tree_proto
local function plant_tree_name()
  if tree_proto == nil then
    tree_proto = forest.tree(function(name) return prototypes.entity[name] ~= nil end) or false
  end
  return tree_proto or nil
end

-- A planting spot for this hut, or (with `count_only`) how many it can see - the status line asks the same
-- question the trip asks, so "nothing to plant" never disagrees with what the forester actually does.
local function plant_scan(colony, hut, count_only)
  local s, base = hut.entity.surface, hut.entity.position
  local tree_name = plant_tree_name()
  if not tree_name then return count_only and 0 or nil end
  local trees = {}
  -- RADIUS + SPACING, not just RADIUS: a spot on the outer ring must still see a tree standing just past it.
  for _, t in ipairs(s.find_entities_filtered{position = base, radius = forest.RADIUS + forest.SPACING, type = "tree"}) do
    if t.valid then trees[#trees + 1] = t.position end
  end
  local cands = forest.candidates(base, forest.RADIUS)
  local function accept(spot)
    local owner = territory.owner_at(colony.surface_index, spot)
    if not (owner == nil or owner == colony.id) then return false end
    if not forest.plantable(s.get_tile(spot).name) then return false end
    if colony.claimed[plant_key(spot)] then return false end
    return s.can_place_entity{name = tree_name, position = spot, force = "neutral"}
  end
  if not count_only then return forest.choose(cands, trees, accept) end
  local n = 0
  for _, spot in ipairs(cands) do
    if not forest.blocked(spot, trees) and accept(spot) then n = n + 1 end
  end
  return n
end

-- Plant the claimed hole (#97): the hut pays one wood, the world gets one tree. Everything is re-checked
-- because the walk took time - the player may have paved over the spot, built on it, or another tree may have
-- grown into the gap. Returns true only when a tree actually stands there, so a wasted walk costs no spade.
local function plant(colony, hut, st)
  if st.site_key then colony.claimed[st.site_key] = nil end
  local spot = st.site
  if not (spot and spot.x and hut.entity.valid) then return false end
  local s = hut.entity.surface
  local tree_name = plant_tree_name()
  if not tree_name then return false end
  local owner = territory.owner_at(colony.surface_index, spot)
  if not (owner == nil or owner == colony.id) then return false end
  if not forest.plantable(s.get_tile(spot).name) then return false end
  if not s.can_place_entity{name = tree_name, position = spot, force = hut.entity.force} then return false end
  if hut.entity.remove_item{name = "wood", count = forest.SAPLING_COST} < forest.SAPLING_COST then return false end
  local tree = s.create_entity{name = tree_name, position = spot, force = hut.entity.force}
  if not tree then
    hut.entity.insert{name = "wood", count = forest.SAPLING_COST}   -- the engine refused: the wood is not spent
    return false
  end
  stats.consumed(colony, "wood", forest.SAPLING_COST)
  colony.ledger_cache = nil
  popup(s, spot, "🌱")
  return true
end

-- Harvest only in range and never on another colony's land (design §2.1), preferring the nearest site so
-- colonists visibly work the forest / berry patch / ore next to their hut instead of walking to a random
-- tree on the far edge of the radius.
local function find_site(colony, e, hut, is_overflow, home)
  local s, base = e.surface, hut.entity.position
  local radius = hut.job == "forage" and colony_mod.FORAGE_RADIUS or colony_mod.HUT_RADIUS
  local in_territory = function(t) return harvestable(colony, t) end
  local free = function(t) return in_territory(t) and not colony.claimed[key(t)] end
  if hut.job == "forage" then
    if not (is_overflow and colony_mod.overflow_allowed(colony, "colony-forage")) and colony_mod.quota_met(colony, "colony-forage") then
      return nil, "colony-forage"
    end
    return nearest(s.find_entities_filtered{name = "colony-forage-patch", position = base, radius = radius}, base, free, home)
  elseif hut.job == "chop" then
    if not (is_overflow and colony_mod.overflow_allowed(colony, "wood")) and colony_mod.quota_met(colony, "wood") then
      return nil, "wood"
    end
    return nearest(s.find_entities_filtered{position = base, radius = radius, type = "tree"}, base, free, home)
  elseif hut.job == "mine" then
    -- Ore priority: work the best-ranked ore that is actually in range.
    -- Ores sharing a rank round robin or follow downstream demand.
    -- Quota check (#84): skip any ore that has reached its quota; switch to the next open ore.
    -- Only report quota when *every* active ore is met: one met ore (coal) must never popup-claim the
    -- hut is capped while iron is still wanted, or claim a missing site is a quota problem.
    local any_active, all_met, last_met = false, true, nil
    -- Ore priority: the hut's own ranks where it has set them; the colony material rank fills in the
    -- gaps (#91), so a town that cares about iron starts on iron without the player clicking the hut.
    for _, group in ipairs(eff_ore_groups(colony, hut)) do
      local available = {}
      for _, ore in ipairs(group.ores) do
        any_active = true
        local met = colony_mod.quota_met(colony, ore)
        if met and not (is_overflow and colony_mod.overflow_allowed(colony, ore)) then
          last_met = ore
        else
          all_met = false
          local site = nearest(s.find_entities_filtered{position = base, radius = radius, type = "resource", name = ore}, base, in_territory, home)
          local rock = nearest(find_rocks(s, base, radius, ore), base, in_territory, home)
          if site and rock then
            if dist2(rock.position, base) < dist2(site.position, base) then site = rock end
          else
            site = site or rock
          end
          if site then
            available[#available + 1] = {ore = ore, site = site, demand = colony_ore_demand(colony, ore)}
          end
        end
      end

      if #available > 0 then
        -- Prefer ores that have active downstream demand in the colony
        local demanded = {}
        for _, entry in ipairs(available) do
          if entry.demand > 0 then demanded[#demanded + 1] = entry end
        end
        local candidates
        if #demanded > 0 then
          candidates = demanded
        else
          local led = colony_mod.ledger_snapshot(colony)
          local totals = led and led.totals or {}
          local missing_ores = {}
          for _, entry in ipairs(available) do
            if (totals[entry.ore] or 0) == 0 then
              missing_ores[#missing_ores + 1] = entry
            end
          end
          if #missing_ores > 0 then
            candidates = missing_ores
          else
            candidates = available
          end
        end

        -- Round robin among candidates sharing this rank
        local cursor = ((hut.ore_cursor or 0) % #candidates) + 1
        hut.ore_cursor = cursor
        local chosen = candidates[cursor]
        return chosen.site, nil, chosen.ore
      end
    end
    if any_active and all_met then
      hut.quota_met = true
      hut.quota_item = last_met
      return nil, last_met
    end
    return nil
  elseif hut.job == "preserve" then
    -- The smokehouse, kitchen or toolsmith is its own workplace, and it can only work when it holds its inputs.
    -- Returning nil leaves it unstaffed (and `no_site` stops the town from thrashing on it for a while).
    return preserve_ready(colony, hut) and hut.entity
  elseif hut.job == "fish" then
    if not (is_overflow and colony_mod.overflow_allowed(colony, "colony-fish")) and colony_mod.quota_met(colony, "colony-fish") then
      return nil, "colony-fish"
    end
    -- The dock is the workplace: there is no world entity to harvest, the water is the resource, and whether
    -- there is enough of it was settled when the dock was built (model/fishing.lua). Everyone fishes the same
    -- dock, so it is never claimed.
    return hut.entity
  elseif hut.job == "guard" then
    -- The tower is the workplace: unmanned posts close automatically when its rifles are gone (labour slots).
    return hut.entity
  elseif hut.job == "hunt" then
    if not (is_overflow and colony_mod.overflow_allowed(colony, "colony-meat")) and colony_mod.quota_met(colony, "colony-meat") then
      return nil, "colony-meat"
    end
    -- Game roams, so it is picked by position *now*; the engine's attack command then does the chasing.
    -- One animal is claimed at a time so three hunters do not all shoot the same boar.
    local list = {}
    for un, rec in pairs(colony.animals or {}) do
      local a = rec.entity
      if a.valid and not colony.claimed["boar:" .. un] and dist2(a.position, base) <= radius * radius
          and in_territory(a) then
        list[#list + 1] = {unit_number = un, position = a.position, entity = a}
      end
    end
    local pick = hunting.nearest(list, base, radius)
    return pick and pick.entity
  elseif hut.job == "farm" then
    if not (is_overflow and colony_mod.overflow_allowed(colony, "colony-produce")) and colony_mod.quota_met(colony, "colony-produce") then
      return nil, "colony-produce"
    end
    -- Ripe plots first (food now), then fallow plots (plant for later); then the same site order as anywhere
    -- else: nearest the hut, home breaking ties inside a distance band (#93).
    local best, best_ripe, best_key, r2 = nil, false, nil, radius * radius
    for un, plot in pairs(colony.plots or {}) do
      local pe = plot.entity
      if not pe.valid then
        colony.plots[un] = nil
      elseif (plot.stage == farm.FALLOW or plot.stage == farm.RIPE) and not colony.claimed[key(pe)]
          and in_territory(pe) and dist2(pe.position, base) <= r2 then
        local ripe = plot.stage == farm.RIPE
        local k = sites.key(pe, base, home)
        local better
        if not best then better = true
        elseif ripe ~= best_ripe then better = ripe
        else better = sites.less(k, best_key) end
        if better then best, best_ripe, best_key = pe, ripe, k end
      end
    end
    return best
  elseif hut.job == "forest" then
    -- The hut is the workplace, but the *site* is the hole in the ground it plants in, so the colonist really
    -- walks out to it (like a harvester) instead of planting through the wall (#97).
    if not forest_ready(hut) then return nil end
    return plant_scan(colony, hut)
  elseif hut.job == "research" then
    -- The archive or university is its own workplace (#42). Scholars staff the facility when it holds science packs.
    local packs = science.PACKS_BY_LAB[hut.entity.name] or {}
    local contents = chest_contents(hut.entity)
    if not contents then return nil end
    local have = false
    for _, p in ipairs(packs) do
      if (contents[p] or 0) > 0 then have = true; break end
    end
    return have and hut.entity or nil
  elseif hut.job == "heal" then
    -- A Clinic (#47) is its own workplace: doctors go on duty while it holds medicine and someone is sick.
    if (colony.sick_count or 0) > 0 and hut.entity.get_item_count(illness.MEDICINE) > 0 then return hut.entity end
    return nil
  end
end

-- How many harvestable sites the hut can currently see (GUI feedback for "nothing in range").
function M.site_count(h)
  local colony = storage.colonies[h.colony_id]
  if not (colony and h.entity.valid) then return 0 end
  if h.job == "guard" then return nil end   -- not a resource job; no quota to miss and the tower always stands
  if h.job == "research" or h.job == "preserve" or h.job == "fish" or h.job == "heal" then return 1 end
  if h.job == "forest" then
    -- "Nothing to plant" is only a fact once the hut can actually plant: an empty chest is reported as a supply
    -- problem instead, so the status line never tells the player to move a hut that just needs wood.
    if not forest_ready(h) then return nil end
    return plant_scan(colony, h, true)
  end
  local s, base = h.entity.surface, h.entity.position
  local radius = h.job == "forage" and colony_mod.FORAGE_RADIUS or colony_mod.HUT_RADIUS
  local in_territory = function(t) return harvestable(colony, t) end
  local free = function(t) return in_territory(t) and not colony.claimed[key(t)] end
  if h.job == "farm" then
    local n = 0
    for _, plot in pairs(colony.plots or {}) do
      if plot.entity.valid and (plot.stage == farm.FALLOW or plot.stage == farm.RIPE) and free(plot.entity) then n = n + 1 end
    end
    return n
  end
  if h.job == "mine" then
    local n = 0
    for _, ore in ipairs(mine_plan.order(h.ores)) do
      for _, e in ipairs(s.find_entities_filtered{position = base, radius = radius, type = "resource", name = ore}) do
        if e.valid and free(e) then n = n + 1 end
      end
      for _, e in ipairs(find_rocks(s, base, radius, ore)) do
        if free(e) then n = n + 1 end
      end
    end
    return n
  end
  if h.job == "hunt" then
    local n = 0
    local r2 = radius * radius
    for un, rec in pairs(colony.animals or {}) do
      local a = rec.entity
      if a and a.valid and not colony.claimed["boar:" .. un] and dist2(a.position, base) <= r2 and in_territory(a) then
        n = n + 1
      end
    end
    return n
  end
  local list
  if h.job == "forage" then list = s.find_entities_filtered{name = "colony-forage-patch", position = base, radius = radius}
  else list = s.find_entities_filtered{position = base, radius = radius, type = "tree"} end
  local n = 0
  for _, e in ipairs(list) do if e.valid and free(e) then n = n + 1 end end
  return n
end

-- What a colonist is carrying, drawn over its head (always, not only in alt-mode), so goods visibly travel
-- instead of vanishing from one chest and appearing in another. Refreshed whenever the colonist is sent
-- somewhere or goes idle, which is exactly when its load can have changed.
local function show_carry(e)
  local un = e.unit_number
  local st = storage.unit_state[un]
  local item = st and st.state ~= "to_pickup" and st.state ~= "to_pool" and st.carry and st.carry[1] and st.carry[1].item
  local sprites = storage.carry_sprites
  local cur = sprites[un]
  if cur and cur.item == item and cur.obj.valid then return end
  if cur and cur.obj.valid then cur.obj.destroy() end
  sprites[un] = nil
  if item and prototypes.item[item] then
    sprites[un] = {item = item, obj = rendering.draw_sprite{sprite = "item/" .. item, surface = e.surface,
      target = {entity = e, offset = {0, -1.1}}, x_scale = 0.4, y_scale = 0.4}}
  end
end
M.show_carry = show_carry

local function go(e, dest, radius)
  local cmd = {type = defines.command.go_to_location, radius = radius, distraction = defines.distraction.none}
  if type(dest) == "table" and dest.x then cmd.destination = dest else cmd.destination_entity = dest end
  e.commandable.set_command(cmd)
  show_carry(e)
end
M.go = go

-- Hunting (#79): the engine does the chasing and the shooting. The colonist prototype carries a ranged
-- hitscan attack and the animal is on a force nobody is at war with, so this is a real kill, with real
-- damage, and no aggro to the colony.
function M.command_attack(e, animal)
  if not (e and e.valid and animal and animal.valid) then return end
  e.commandable.set_command{type = defines.command.attack, target = animal,
    distraction = defines.distraction.none}
end

-- Haul planning ----------------------------------------------------------------------------------
-- A house that drank from a water tower this evaluation keeps an empty water shelf by design: skip the water
-- need in its haul plan, or a hauler is sent to "refill" a tank the tower already serves (#D1, #96).
-- `housing.TOWER_SERVED` is the one shared set, also used by the house panel so it shows no phantom request.

-- House demand: critical (already unmet / empty) beats buffering a well-stocked house.
local function house_offer(colony, h)
  if h.logistics_enabled == false then return nil end
  -- The band and the demand list are `model/housing.lua`'s business (#22): this is only the adapter.
  local plan = housing.plan(housing.TIERS[h.kind], colony_mod.house_stock_cached(h), h.inflight,
    colony_mod.is_powered(h), h.mouths or h.occupants or 0, h.sat,
    h.tower_served and housing.TOWER_SERVED or nil)
  if not plan then return nil end
  return {kind = "supply", house = h, entity = h.entity, pos = h.entity.position,
    priority = plan.critical and haul_plan.PRIORITY.critical or haul_plan.PRIORITY.request,
    building_priority = h.priority or 3,
    key = h.entity.unit_number, demands = plan.demands}
end

local function hut_offer(h)
  if h.logistics_enabled == false then return nil end
  local def, tools = M.hut_info(h)
  if def.tools or def.tool then
    -- A hut the player has closed (limit 0) asks for nothing: an unmanned Watchtower must not pull rifles/weapons out
    -- of the hall (#56). Weapons already in the tower stay there, ready for the player to man it.
    if (h.limit or def.capacity) <= 0 then return nil end
    local colony = storage.colonies[h.colony_id]
    local contents = chest_contents(h.entity) or {}
    -- Weapon choice: the best weapon the colony can supply, else the best one the hut already holds, else the
    -- hut's default tool. Vanilla firearms need no colony research gate: if the player hauls a gun in, it is
    -- used. (Removed `colony-firearms`, which only gated this preference.)
    local primary_tool = def.tool
    if def.tools then
      local stock = colony and colony_mod.stock_table(colony) or {}
      if def.job == "chop" or def.job == "mine" or def.job == "farm" then
        -- Steel ladder (#95): best tier in colony stock, else best already in the hut, else tier-1.
        -- Haul delivers steel when steel is in stock; the Toolsmith still covers tier-1 gaps first.
        primary_tool = labour.best_tool(stock, def.tools) or labour.best_tool(contents, def.tools) or def.tool
      else
        primary_tool = garrison.best_weapon(stock) or garrison.best_weapon(contents) or def.tool
      end
    end
    local inflight = 0
    if def.tools then
      for _, t in ipairs(def.tools) do inflight = inflight + (h.inflight[t] or 0) end
    elseif primary_tool then
      inflight = h.inflight[primary_tool] or 0
    end
    if tools == 0 then
      -- A hut with no tool cannot work at all, so it asks for exactly one before any hut tops up. Without
      -- this an older hut's full-capacity request ate a scarce supply and a newer hut (often the one built
      -- further out) never got its first tool. Once one is on the way, wait for it rather than pile up.
      if inflight > 0 then return nil end
      return {kind = "supply", hut = h, entity = h.entity, pos = h.entity.position,
        priority = haul_plan.PRIORITY.tools, building_priority = h.priority or 3, key = h.entity.unit_number,
        deficit = def.capacity * 10 + 1, demands = {{item = primary_tool, count = 1}}}
    end
    local demands = {}
    -- Ammunition before more weapons: a tower holding a pistol with no magazine used to keep asking for
    -- more pistols and never for a magazine, so its gun was never loaded. One trip can carry both.
    if def.tools then
      local ammo_item, ammo_deficit, have_ammo, ammo_target, batch = garrison.ammo_wanted(contents, h.inflight)
      local threshold = math.floor((ammo_target or 1) * 0.5)
      if ammo_item and (have_ammo <= threshold or ammo_deficit >= (batch or 1) or (h.priority and h.priority <= 2))
          and colony and colony_mod.stock_count(colony, ammo_item) > 0 then
        demands[#demands + 1] = {item = ammo_item, count = ammo_deficit}
      end
    end
    local want = math.min(def.capacity, h.limit or def.capacity) - tools - inflight
    local has_spare_tool = true
    if want >= 1 and def.inputs and colony then
      -- Don't let an unavailable spare tool hide `def.inputs` (e.g. Forester wood or Farm fertilizer).
      local check_tools = def.tools or {primary_tool}
      has_spare_tool = false
      for _, t in ipairs(check_tools) do
        if colony_mod.stock_count(colony, t) > 0 then has_spare_tool = true; break end
      end
      if not has_spare_tool then
        local ts = M.toolsmith_of(colony)
        local ts_contents = ts and ts.entity and ts.entity.valid and chest_contents(ts.entity)
        if ts_contents then
          for _, t in ipairs(check_tools) do
            if (ts_contents[t] or 0) > 0 then has_spare_tool = true; break end
          end
        end
      end
    end
    if want >= 1 and has_spare_tool then
      demands[#demands + 1] = {item = primary_tool, count = want}
    end
    if #demands > 0 then
      return {kind = "supply", hut = h, entity = h.entity, pos = h.entity.position,
        priority = (want >= 1 and has_spare_tool) and haul_plan.PRIORITY.tools or haul_plan.PRIORITY.request,
        building_priority = h.priority or 3, key = h.entity.unit_number,
        demands = demands}
    end
    if def.inputs then
      local input_demands = {}
      local input_contents = chest_contents(h.entity) or {}
      for _, inp in ipairs(def.inputs) do
        local target = inp.count
        local have = (input_contents[inp.item] or 0) + (h.inflight[inp.item] or 0)
        local deficit = target - have
        local threshold = math.floor(target * 0.5)
        if deficit > 0 and (have <= threshold or deficit >= 3 or (h.priority and h.priority <= 2)) then
          input_demands[#input_demands + 1] = {item = inp.item, count = deficit}
        end
      end
      if #input_demands > 0 then
        return {kind = "supply", hut = h, entity = h.entity, pos = h.entity.position,
          priority = haul_plan.PRIORITY.request, building_priority = h.priority or 3, key = h.entity.unit_number,
          demands = input_demands}
      end
    end
    return nil
  end
  -- No tool: the hut asks for its inputs instead (#81, #44, #42). A request, not a critical need, so houses are always
  -- served first and a smokehouse, kitchen or archive can never eat the town's dinner.
  local demands
  if h.job == "research" then
    demands = science.wants(h.entity.name, chest_contents(h.entity) or {}, h.inflight)
  elseif h.job == "heal" then
    demands = illness.wants(h.entity.get_item_count(illness.MEDICINE), h.inflight[illness.MEDICINE])
  elseif h.entity.name == toolsmith.NAME then
    -- Materials only while there is a tool to make: an idle Toolsmith does not hoard wood and iron.
    -- Steel buffer is only asked for while a steel tool is wanted (#95), passed via `wanted`.
    local colony = storage.colonies[h.colony_id]
    local wanted_list = colony and toolsmith_wanted(colony) or {}
    demands = (#wanted_list > 0) and toolsmith.wants(chest_contents(h.entity) or {}, h.inflight, wanted_list) or {}
  elseif h.entity.name == "colony-kitchen" then
    demands = kitchen.wants(chest_contents(h.entity) or {}, h.inflight)
  elseif h.entity.name == "colony-cannery" then
    demands = cans.wants(chest_contents(h.entity) or {}, h.inflight)
  else
    demands = preserve.wants(chest_contents(h.entity) or {}, h.inflight)
  end
  if #demands == 0 then return nil end
  return {kind = "supply", hut = h, entity = h.entity, pos = h.entity.position,
    priority = haul_plan.PRIORITY.request, building_priority = h.priority or 3, key = h.entity.unit_number,
    demands = demands}
end

-- Finished goods sit in the hut until a hauler clears them, so the hut is the local stockpile and the
-- colonist never walks every load home. Everything except the hut's own tool is fair game.
-- For lab entities, collects from defines.inventory.lab_trash so spoilage is composted (#42).
local function hut_collect_offer(h, colony)
  if h.logistics_enabled == false then return nil end
  local def = labour.HUTS[h.entity.name]
  if h.job == "guard" then return nil end   -- a garrison produces nothing; its rifles are not output
  local inv = h.entity.type == "lab"
    and h.entity.get_inventory(defines.inventory.lab_trash)
    or h.entity.get_inventory(defines.inventory.chest)
  if not (def and inv and not inv.is_empty()) then return nil end
  local demands, available, keep = {}, {}, {}
  for _, item in ipairs(def.keep or {}) do keep[item] = true end
  local total_available = 0
  local has_food = false
  for _, c in ipairs(inv.get_contents()) do
    -- Inputs stay put: a Smokehouse's salt and raw food are not output to be hauled away (#81).
    local is_tool = (c.name == def.tool)
    if def.tools then
      for _, t in ipairs(def.tools) do if c.name == t then is_tool = true; break end end
    end
    if not is_tool and not keep[c.name] then
      demands[#demands + 1] = {item = c.name, count = c.count}
      available[c.name] = c.count
      total_available = total_available + c.count
      if c.name == "colony-fish" or c.name == "raw-fish" or c.name == "colony-meat"
        or c.name == "colony-forage" or c.name == "colony-produce"
        or c.name == "colony-bread" or c.name == "colony-preserved-fish"
        or c.name == "colony-preserved-meat" or c.name == "colony-canned-fish"
        or c.name == "colony-canned-meat" then
        has_food = true
      end
    end
  end
  if #demands == 0 then return nil end

  local is_toolsmith = (h.entity.name == "colony-toolsmith")
  local has_tool = is_toolsmith
  if not has_tool then
    for item in pairs(available) do
      if workshop.RECIPES and workshop.RECIPES[item] then
        has_tool = true
        break
      end
    end
  end

  local priority = haul_plan.PRIORITY.hut_output
  local is_critical = has_food and colony and (colony_mod.food_in(colony) < 10)
  local is_full = inv.is_full and inv.is_full()
  local is_urgent = is_full or ((h.priority or 3) <= 2) or ((h.limit or def.capacity or 1) <= 0)

  if is_critical then
    priority = haul_plan.PRIORITY.critical
  elseif has_tool then
    priority = haul_plan.PRIORITY.tools
  elseif is_urgent then
    priority = haul_plan.PRIORITY.urgent_collect
  else
    if total_available < 4 then return nil end
  end

  return {kind = "collect", hut = h, entity = h.entity, pos = h.entity.position,
    priority = priority, building_priority = h.priority or 3, key = h.entity.unit_number,
    demands = demands, available = available}
end

-- Crates (#33): a supply crate is a provider (empty it into stock), a demand crate is a requester (fill it
-- to the player's filters). A warehouse needs no offer of its own: colony.stock_count/take_stock/put_stock
-- already treat it as colony storage, both as a source and as overflow.
local function crate_contents(c) return chest_contents(c.entity) end

-- A bin's finished fertilizer, offered like a supply crate's contents.
local function bin_offer(b)
  local n = b.entity.get_item_count(compost.PRODUCT)
  if n < 1 then return nil end
  return {kind = "collect", bin = b, entity = b.entity, pos = b.entity.position,
    priority = haul_plan.PRIORITY.collect, building_priority = 3, key = b.entity.unit_number,
    demands = {{item = compost.PRODUCT, count = n}}, available = {[compost.PRODUCT] = n}}
end

-- A salt pan's contents, offered exactly like a supply crate's: evaporation is nobody's job, but hauling the
-- salt away is (#81).
local function salt_offer(pan, colony)
  local n = pan.entity.get_item_count(salt.ITEM)
  if n < 1 then return nil end
  local has_salt = colony and colony_mod.stock_count(colony, salt.ITEM) > 0
  if has_salt and n < 4 and not salt.full(n) and ((pan.priority or 3) > 2) then return nil end
  local is_urgent = salt.full(n) or ((pan.priority or 3) <= 2)
  local priority = is_urgent and haul_plan.PRIORITY.urgent_collect or haul_plan.PRIORITY.collect
  return {kind = "collect", pan = pan, entity = pan.entity, pos = pan.entity.position,
    priority = priority, building_priority = pan.priority or 3, key = pan.entity.unit_number,
    demands = {{item = salt.ITEM, count = n}}, available = {[salt.ITEM] = n}}
end

-- A well's water, offered like a salt pan's: generation is nobody's job, but hauling the water
-- away is (#43).
local function well_offer(w, colony)
  local n = w.entity.get_item_count(well.ITEM)
  if n < 1 then return nil end
  local has_water = colony and colony_mod.stock_count(colony, well.ITEM) > 0
  if has_water and n < 6 and not well.full(n) and ((w.priority or 3) > 2) then return nil end
  local is_urgent = well.full(n) or ((w.priority or 3) <= 2)
  local priority = is_urgent and haul_plan.PRIORITY.urgent_collect or haul_plan.PRIORITY.collect
  return {kind = "collect", well = w, entity = w.entity, pos = w.entity.position,
    priority = priority, building_priority = w.priority or 3, key = w.entity.unit_number,
    demands = {{item = well.ITEM, count = n}}, available = {[well.ITEM] = n}}
end

local function crate_supply_offer(c)
  if c.logistics_enabled == false then return nil end
  local contents = crate_contents(c)
  if not contents then return nil end
  local demands = crates.supply(contents)
  if #demands == 0 then return nil end
  return {kind = "collect", crate = c, entity = c.entity, pos = c.entity.position,
    priority = haul_plan.PRIORITY.collect, building_priority = c.priority or 3, key = c.entity.unit_number,
    demands = demands, available = contents}
end

local function crate_demand_offer(c)
  if c.logistics_enabled == false then return nil end
  local contents = crate_contents(c) or {}
  local demands = crates.demands(c.filters, contents, c.inflight, (c.priority or 3) <= 2)
  if #demands == 0 then return nil end
  local priority = (c.priority and c.priority <= 2) and haul_plan.PRIORITY.urgent_collect or haul_plan.PRIORITY.request
  return {kind = "supply", crate = c, entity = c.entity, pos = c.entity.position,
    priority = priority, building_priority = c.priority or 3, key = c.entity.unit_number,
    demands = demands}
end

-- Freight links (#52). The exporter is an ordinary requester: the haul planner fills its crate from A's
-- stock, but links.export_wants clamps every row to the surplus above A's own quota_target (minus what is
-- already claimed by other export crates), so the source colony never ships what it still needs. The importer
-- is an ordinary provider at the collect band: B's own haulers empty it into B's stock through the normal
-- cycle. Both wrappers are thin - all rules are in model/links.lua - and neither adds an event or a scan.
function M.link_export_offer(c, colony, surplus)
  if c.logistics_enabled == false or not colony_mod.link_peer(c) then return nil end
  local demands = links.export_wants(c.filters, crate_contents(c), c.inflight, surplus)
  if #demands == 0 then return nil end
  return {kind = "supply", crate = c, entity = c.entity, pos = c.entity.position,
    priority = haul_plan.PRIORITY.request, building_priority = c.priority or 3,
    key = c.entity.unit_number, demands = demands}
end

function M.link_import_offer(c)
  if c.logistics_enabled == false or not colony_mod.link_peer(c) then return nil end
  local contents = crate_contents(c) or {}
  local demands, available = links.import_wants(c.filters, contents)
  if #demands == 0 then return nil end
  return {kind = "collect", crate = c, entity = c.entity, pos = c.entity.position,
    priority = haul_plan.PRIORITY.collect, building_priority = c.priority or 3,
    key = c.entity.unit_number, demands = demands, available = available}
end

-- Surplus available to every export crate of this colony, keyed by item. Computed once per assignment from
-- the same stock snapshot and quota_target the #90 demand system uses; `claimed` is the inflight total over
-- all export crates, so two links cannot both count the same surplus.
function M.link_export_surplus(colony, exports)
  local stock, items, surplus = colony_mod.stock_table(colony), {}, {}
  for _, c in ipairs(exports) do
    if c.role == links.EXPORT then
      for i = 1, crates.FILTER_ROWS do
        local f = c.filters and c.filters[i]
        if f and f.item then items[f.item] = true end
      end
    end
  end
  for item in pairs(items) do
    local claimed = 0
    for _, c in ipairs(exports) do
      if c.role == links.EXPORT then claimed = claimed + ((c.inflight and c.inflight[item]) or 0) end
    end
    local reserve = colony_mod.quota_target(colony, item)
    surplus[item] = math.max(0, (stock[item] or 0) - reserve - claimed)
  end
  return surplus
end

local function machine_demands(m)
  local out = {}
  for _, req in pairs(m.requests or {}) do
    local target = req.count
    local current = m.entity.get_item_count(req.item)
    local have = current + (m.inflight[req.item] or 0)
    local want = target - have
    local threshold = math.max(0, math.floor(target * 0.5))
    if want >= 1 and (have <= threshold or want >= 10 or (m.priority and m.priority <= 2)) then
      local deficit = target - current
      out[#out + 1] = {item = req.item, count = deficit}
    end
  end
  table.sort(out, function(a, b) return a.item < b.item end)
  return out
end
M.machine_demands = machine_demands

-- A produced intermediate the player capped in the ledger stops being collected at base + downstream
-- demand (#54): with no obvious sink (no opted-in machine eating it) the base is the sensible default
-- 20 (quota.RESOURCES default), so plates never pile up to infinity; a consuming machine is the sink
-- that exits the system and raises the ceiling to base + demand, so haulers keep feeding it 1:1. The
-- machine's output backs up and it stalls until demand or a higher cap moves the line. A cap of 0
-- means unlimited (player opted out explicitly).
local function supply_capped(colony, item)
  local def = quota.RESOURCES[item]
  if not (def and def.category == "supply") then return false end
  local tgt = colony_mod.quota_target(colony, item)
  if tgt <= 0 then return false end
  return colony_mod.stock_count(colony, item) >= tgt
end
M.supply_capped = supply_capped

-- Same demand list? `machine_demands` builds a fresh table on every sweep, so comparing by identity marked the
-- machine dirty every time for any machine with requests (and the GUI re-read it on every frame).
local function same_need(a, b)
  if (a == nil) ~= (b == nil) then return false end
  if not a then return true end
  if #a ~= #b then return false end
  for i = 1, #a do
    if a[i].item ~= b[i].item or a[i].count ~= b[i].count then return false end
  end
  return true
end
M.same_need = same_need

function M.refresh_machine(colony, m)
  if not (m and m.entity and m.entity.valid) then return end
  local has, need, capped = false, nil, false
  if m.enabled then
    if m.collect then
      local inv = m.entity.get_output_inventory()
      if inv and not inv.is_empty() then
        capped = true   -- until an item that is not at its cap shows up
        for _, c in ipairs(inv.get_contents()) do
          if not supply_capped(colony, c.name) then
            has, capped = true, false
            break
          end
        end
      end
    end
    if next(m.requests or {}) and not capped then
      need = machine_demands(m)
      if #need == 0 then need = nil end
    end
  end
  if has ~= (m.has_output or false) or not same_need(need, m.need) or capped ~= (m.capped or false) then
    m.has_output = has
    m.need = need
    m.capped = capped
    if colony then colony.machine_dirty = true end
  end
end

-- Offers use the need list the sweep cached, so an assignment never touches a machine inventory. In-flight
-- loads are subtracted here because they change between sweeps.
local function machine_offer(m)
  if not m.entity.valid or not m.enabled or m.entity.type == "entity-ghost" or (m.blocked_until or 0) > game.tick then return nil end
  if m.capped then return nil end   -- output has nowhere to go: do not haul inputs into a stalled machine
  local need = m.need
  if not need then return nil end
  local demands, any = {}, false
  for _, d in ipairs(need) do
    local n = d.count - (m.inflight[d.item] or 0)
    if n >= 1 then demands[#demands + 1] = {item = d.item, count = n}; any = true end
  end
  if not any then return nil end
  return {kind = "supply", machine = m, entity = m.entity, pos = m.entity.position,
    priority = haul_plan.PRIORITY.request, building_priority = m.priority or 4, key = m.entity.unit_number, demands = demands}
end

-- Finished products leave the machine now; the load is filled from the machine, not the hall.
local function collect_offer(colony, m)
  -- #59 defence in depth: even a record poisoned by an older save must never offer turret ammo as output.
  if not m.entity.valid or not m.enabled or not turret_model.safe_collect(m.entity.type, m.collect) then return nil end
  local inv = m.entity.get_output_inventory()
  if not inv or inv.is_empty() then
    if m.has_output then m.has_output, colony.machine_dirty = false, true end   -- emptied since the sweep
    return nil
  end
  local demands, available = {}, {}
  local total = 0
  for _, c in ipairs(inv.get_contents()) do
    if not supply_capped(colony, c.name) then
      demands[#demands + 1] = {item = c.name, count = c.count}
      available[c.name] = (available[c.name] or 0) + c.count
      total = total + c.count
    end
  end
  if total == 0 then return nil end
  local is_full = inv.is_full and inv.is_full()
  local is_urgent = is_full or ((m.priority or 4) <= 2)
  local priority = is_urgent and haul_plan.PRIORITY.urgent_collect or haul_plan.PRIORITY.collect
  return {kind = "collect", machine = m, entity = m.entity, pos = m.entity.position,
    priority = priority, building_priority = m.priority or 4, key = m.entity.unit_number,
    demands = demands, available = available}
end
M.collect_offer = collect_offer   -- test hook (#59): pin that a loaded turret never yields a collect offer

-- Slice sweep (#75): the only place that touches machine inventories when nobody is asking for a haul.
-- Each machine is visited every MACHINE_SWEEP_TICKS * MACHINE_SWEEP_SHARE ticks; the sweep records what
-- it saw (has_output, need) and assignment reads those flags. A machine's own request therefore lags by
-- at most one sweep, which is invisible next to the time a colonist spends walking.
scheduler.register("work.machine_sweep", function(d)
  local colony = storage.colonies[d.colony_id]
  if not (colony and colony.hall and colony.hall.valid) then return end
  local ids = machine_ids(colony)
  local n = #ids
  if n > 0 then
    local step = math.max(1, math.ceil(n / M.MACHINE_SWEEP_SHARE))
    local cursor = colony.machine_cursor or 1
    local changed = false
    for i = 0, step - 1 do
      local m = colony.machines[ids[(cursor - 1 + i) % n + 1]]
      if m and m.entity.valid then
        local has, need = false, nil
        if m.enabled then
          if m.collect then
            local inv = m.entity.get_output_inventory()
            has = inv ~= nil and not inv.is_empty()
          end
          if next(m.requests or {}) then
            need = machine_demands(m)
            if #need == 0 then need = nil end
          end
        end
        if has ~= (m.has_output or false) then m.has_output, changed = has, true end
        -- Health is read here too: construct.scan used to read it for every machine every 300 ticks,
        -- which was a 13 ms tick at 2000 machines (#75).
        local hurt = construct.needs_repair(m.entity.health, m.entity.max_health)
        if hurt ~= (m.damaged or false) then m.damaged, changed = hurt, true end
        -- Badge tint (world view of the supply network): green stocked, orange waiting on a hauler, red
        -- starved because the colony has none. Only recoloured when the state flips.
        local state = "ok"
        if need then
          state = "wait"
          for _, req in ipairs(need) do
            if colony_mod.stock_count(colony, req.item) <= 0 and (m.inflight[req.item] or 0) <= 0 then state = "starved"; break end
          end
        end
        if state ~= m.badge_state and m.badge and m.badge.valid then
          m.badge_state = state
          m.badge.color = state == "ok" and {0.4, 1, 0.4} or (state == "wait" and {1, 0.75, 0.3} or {1, 0.3, 0.3})
        end
        if need and not m.need then m.need, changed = need, true
        elseif not need and m.need then m.need, changed = nil, true
        else m.need = need end
      end
    end
    colony.machine_cursor = (cursor - 1 + step) % n + 1
    if changed then colony.machine_dirty = true end
  end
  scheduler.after(M.MACHINE_SWEEP_TICKS, "work.machine_sweep", d)
end)

-- Cars a pool has out on the road right now (a handful at most, so counting beats keeping a counter in sync).
local function trucks_out(pool)
  local n = 0
  for _, t in pairs(storage.trucks or {}) do if t.pool == pool then n = n + 1 end end
  return n
end

-- A Motor Pool (#60) asks for fuel, and for cars while the colony has any in stock.
local function pool_offer(colony, p)
  local demands = motor.wants(chest_contents(p.entity) or {}, p.inflight,
    {[motor.CAR] = colony_mod.stock_count(colony, motor.CAR)}, trucks_out(p))
  if #demands == 0 then return nil end
  return {kind = "supply", pool = p, entity = p.entity, pos = p.entity.position,
    priority = haul_plan.PRIORITY.request, building_priority = 3, key = p.entity.unit_number,
    demands = demands}
end

-- A Tavern (#48) asks for ale up to its stock line.
local function tavern_offer(t)
  local demands = recreation.wants(t.entity.get_item_count(recreation.ITEM), t.inflight[recreation.ITEM])
  if #demands == 0 then return nil end
  return {kind = "supply", tavern = t, entity = t.entity, pos = t.entity.position,
    priority = haul_plan.PRIORITY.request, building_priority = 3, key = t.entity.unit_number,
    demands = demands}
end

-- A Canteen (#50) asks for food, any kind, up to its stock line.
local function canteen_offer(colony, c)
  local have = 0
  for _, item in ipairs(colony_mod.MEAL_ITEMS) do have = have + c.entity.get_item_count(item) end
  local inflight = 0
  for _, n in pairs(c.inflight) do inflight = inflight + n end
  local demands = commute.wants(colony_mod.MEAL_ITEMS, have, inflight)
  if #demands == 0 then return nil end
  return {kind = "supply", canteen = c, entity = c.entity, pos = c.entity.position,
    priority = haul_plan.PRIORITY.request, building_priority = 3, key = c.entity.unit_number,
    demands = demands}
end

-- One destination per trip, possibly several item types. Returns an offer with `.load` filled in.
-- `cap` is what the carrier holds: a colonist's hands by default, a truck's bed when one is driving.
local function find_haul_task(colony, cap, hauler_pos)
  local requesters, providers = {}, {}
  for _, h in ipairs(colony_mod.house_list(colony)) do
    local o = house_offer(colony, h); if o then requesters[#requesters + 1] = o end
  end
  for _, h in ipairs(hut_list(colony)) do
    local o = hut_offer(h); if o then requesters[#requesters + 1] = o end
    local c = hut_collect_offer(h, colony); if c then providers[#providers + 1] = c end
  end
  for _, c in ipairs(colony_mod.crate_list(colony, crates.SUPPLY)) do
    local o = crate_supply_offer(c); if o then providers[#providers + 1] = o end
  end
  for _, c in ipairs(colony_mod.crate_list(colony, crates.DEMAND)) do
    local o = crate_demand_offer(c); if o then requesters[#requesters + 1] = o end
  end
  -- Freight links (#52): exporters ask for surplus above the source's own reserve, importers push what the
  -- train delivered into B's stock. Both emit ordinary offers, so haul_plan.match/take_load/inflight need no
  -- changes and there is no extra scheduler chain or per-tick scan.
  local link_crates = colony_mod.crate_list(colony, crates.LINK)
  if #link_crates > 0 then
    local surplus = M.link_export_surplus(colony, link_crates)
    for _, c in ipairs(link_crates) do
      if c.role == links.EXPORT then
        local o = M.link_export_offer(c, colony, surplus); if o then requesters[#requesters + 1] = o end
      else
        local o = M.link_import_offer(c); if o then providers[#providers + 1] = o end
      end
    end
  end
  for _, p in ipairs(colony_mod.salt_pan_list(colony)) do
    local o = salt_offer(p, colony); if o then providers[#providers + 1] = o end
  end
  for _, w in ipairs(colony_mod.well_list(colony)) do
    local o = well_offer(w, colony); if o then providers[#providers + 1] = o end
  end
  -- Armories (#56 remainder): a manned depot asks for gear in the ordinary `tools` band. A limit of 0 emits
  -- no offer at all, so an unmanned Armory never pulls rifles out of the hall.
  for _, a in ipairs(colony_mod.armory_list(colony)) do
    local o = armory.offer(a, colony); if o then requesters[#requesters + 1] = o end
  end
  for _, p in ipairs(colony_mod.pool_list(colony)) do
    local o = pool_offer(colony, p); if o then requesters[#requesters + 1] = o end
  end
  for _, t in ipairs(colony_mod.tavern_list(colony)) do
    local o = tavern_offer(t); if o then requesters[#requesters + 1] = o end
  end
  for _, c in ipairs(colony_mod.canteen_list(colony)) do
    local o = canteen_offer(colony, c); if o then requesters[#requesters + 1] = o end
  end
  local bins = colony_mod.bin_list(colony)
  for _, b in ipairs(bins) do
    local o = bin_offer(b); if o then providers[#providers + 1] = o end
  end

  machine_ids(colony)
  local demand = colony.machine_demand or {}
  local n = #demand
  if n > 0 then
    local take = math.min(n, M.MACHINE_OFFERS_PER_ASSIGN)
    local cursor = colony.machine_offer_cursor or 1
    for i = 0, take - 1 do
      local o = machine_offer(demand[(cursor - 1 + i) % n + 1])
      if o then requesters[#requesters + 1] = o end
    end
    colony.machine_offer_cursor = (cursor - 1 + take) % n + 1
  end
  local output = colony.machine_output or {}
  local no, ocursor = #output, colony.collect_offer_cursor or 1
  if no > 0 then
    local take = math.min(no, M.MACHINE_OFFERS_PER_ASSIGN)
    for i = 0, take - 1 do
      local c = collect_offer(colony, output[(ocursor - 1 + i) % no + 1])
      if c then providers[#providers + 1] = c end
    end
    colony.collect_offer_cursor = (ocursor - 1 + take) % no + 1
  end

  local storages = colony_mod.storage_list(colony)

  local compost_offers = {}
  if #bins > 0 then
    local spoil = colony_mod.stock_count(colony, compost.SOURCE)
    if spoil > 0 then
      local bin = bins[1]
      local band = spoil >= compost.SPOILAGE_PER_FERTILIZER and haul_plan.PRIORITY.collect or haul_plan.PRIORITY.compost
      local src_storage = nil
      for _, s in ipairs(storages) do
        if (s.available[compost.SOURCE] or 0) > 0 then src_storage = s; break end
      end
      compost_offers[1] = {
        priority = band,
        source = src_storage or storages[1],
        bin = bin,
        spoil = spoil,
        item = compost.SOURCE,
        key = bin.entity.unit_number,
      }
    end
  end

  local rank_ctx = {ratings = colony.ratings, demand = colony_mod.demand_table(colony)}
  return haul_plan.match(requesters, providers, storages, compost_offers, cap or M.CARRY_CAP, hauler_pos, rank_ctx)
end
M.find_haul_task = find_haul_task

-- Take the load out of its source. The returned stacks hold the amounts that really left, so a
-- partially filled request can never duplicate items.
local function take_load(colony, offer)
  local taken = {}
  for _, s in ipairs(offer.load or {}) do
    local n = 0
    if offer.kind == "collect" or offer.kind == "direct" then
      local src = offer.source and offer.source.entity
        or (offer.machine and offer.machine.entity)
        or (offer.hut and offer.hut.entity)
        or (offer.crate and offer.crate.entity)
        or (offer.pan and offer.pan.entity)
        or (offer.well and offer.well.entity)
        or (offer.bin and offer.bin.entity)
      if src and src.valid then
        n = src.remove_item{name = s.item, count = s.count}
        if n > 0 and offer.hut then offer.hut.tool_cache, offer.hut.tool_tick = nil, nil end
      end
    else
      local src = offer.source and offer.source.entity
      if src and src.valid then
        n = src.remove_item{name = s.item, count = s.count}
        if n > 0 then colony.stock_cache, colony.storage_cache = nil, nil end
      end
      if n < s.count then
        local extra = colony_mod.take_stock(colony, s.item, s.count - n)
        n = n + extra
      end
    end
    if n and n > 0 then taken[#taken + 1] = {item = s.item, count = n} end
  end
  if #taken == 0 then return nil end
  if offer.kind == "supply" or offer.kind == "direct" then
    local tgt = offer.target or offer.house or offer.machine or offer.hut or offer.crate or offer.pan or offer.pool or offer.tavern or offer.canteen or offer.armory
    local inflight_obj = tgt and (tgt.house or tgt.machine or tgt.hut or tgt.crate or tgt.pan or tgt.pool or tgt.tavern or tgt.canteen or tgt.armory or tgt)
    if inflight_obj and inflight_obj.inflight then
      for _, s in ipairs(taken) do
        inflight_obj.inflight[s.item] = (inflight_obj.inflight[s.item] or 0) + s.count
      end
    end
    return taken, inflight_obj
  end
  return taken, nil
end

local function return_to_hall(colony, stacks)
  local hall = colony.hall
  if not (hall and hall.valid) then return end
  for _, s in ipairs(stacks) do
    if s.item == compost.SOURCE then
      local bin = colony_mod.nearest_bin(colony, hall.position)
      local n = bin and bin.entity.valid and bin.entity.insert{name = s.item, count = s.count} or 0
      local left = s.count - n
      if left > 0 then
        local put = colony_mod.put_stock(colony, s.item, left)
        if put < left then
          hall.surface.spill_item_stack{position = hall.position, stack = {name = s.item, count = left - put}, allow_belts = false}
        end
      end
    else
      local n = colony_mod.put_stock(colony, s.item, s.count)   -- hall first, then warehouses
      if n < s.count then
        hall.surface.spill_item_stack{position = hall.position, stack = {name = s.item, count = s.count - n}, allow_belts = false}
      end
    end
  end
end
M.return_to_hall = return_to_hall

-- Trip start / finish ----------------------------------------------------------------------------
local function stock_map(colony, cost)
  local m = {}
  for _, s in ipairs(cost) do m[s.item] = colony_mod.stock_count(colony, s.item) end
  return m
end

-- Nearest open construction job: repairs first (keep what is already built), then ghosts the colony can pay for.
local function find_construct_site(colony, pos)
  local best, best_d, best_kind, best_cost
  for _, k in ipairs(sorted_keys(colony.repairs or {})) do
    local t = colony.repairs[k]
    if t.valid then
      if not colony.claimed[k] and construct.needs_repair(t.health, t.max_health)
        and colony_mod.stock_count(colony, construct.REPAIR_PACK) > 0 then
        local d = dist2(t.position, pos)
        if not best_d or d < best_d then best, best_d, best_kind = t, d, "repair" end
      end
    else colony.repairs[k] = nil end
  end
  if best then return {kind = best_kind, target = best, key = key(best)} end
  for _, k in ipairs(sorted_keys(colony.ghosts or {})) do
    local g = colony.ghosts[k]
    if g.valid then
      if not colony.claimed[k] and (colony.ghost_blocked[k] or 0) <= game.tick then
        local cost = construct.cost(g.ghost_prototype.items_to_place_this)
        if #cost > 0 and construct.affordable(cost, stock_map(colony, cost)) then
          local d = dist2(g.position, pos)
          if not best_d or d < best_d then best, best_d, best_cost = g, d, cost end
        end
      end
    else colony.ghosts[k] = nil end
  end
  if not best then return nil end
  return {kind = "build", target = best, key = key(best), cost = best_cost}
end

-- A `unit` standing inside a ghost blocks `revive` outright (the engine will not place an entity where a
-- character stands). `go(..., 2)` can leave the builder on its own site, and an idle colonist never steps off
-- by itself, so a blocked site used to be retried forever with the builder standing on it.
local function unit_blocking(site, exclude_un)
  local box = site.bounding_box
  local r = math.max(box.right_bottom.x - box.left_top.x, box.right_bottom.y - box.left_top.y) / 2 + 0.5
  for _, o in ipairs(site.surface.find_entities_filtered{position = site.position, radius = r, type = "unit"}) do
    if o.valid and o.unit_number ~= exclude_un then return o end
  end
end

-- A walkable point just outside the ghost's footprint, on the side the colonist already stands, so it steps
-- off rather than across the site.
local function aside_from(site, from)
  local box = site.bounding_box
  local r = math.max(box.right_bottom.x - box.left_top.x, box.right_bottom.y - box.left_top.y) / 2 + 2.5
  local dx, dy = from.x - site.position.x, from.y - site.position.y
  local len = math.sqrt(dx * dx + dy * dy)
  if len < 0.1 then dx, dy, len = 1, 0, 1 end
  return {x = site.position.x + dx / len * r, y = site.position.y + dy / len * r}
end

-- Pay for the job up front (like a hauler taking a load), then walk there and work. Paying first means a
-- ghost is never half-built by two colonists who both counted the same stock.
local function start_construct(colony, un, e)
  local site = find_construct_site(colony, e.position)
  if not site then return false end
  colony.claimed[site.key] = true
  local carry, got = {}, 0
  if site.kind == "build" then
    for _, s in ipairs(site.cost) do
      local n = colony_mod.take_stock(colony, s.item, s.count)
      if n < s.count then                      -- someone else bought it first: put ours back and wait
        colony.claimed[site.key] = nil
        if n > 0 then colony_mod.put_stock(colony, s.item, n) end
        if #carry > 0 and colony.hall.valid then return_to_hall(colony, carry) end
        return false
      end
      carry[#carry + 1] = {item = s.item, count = n}
      got = got + n
    end
  else
    local n = colony_mod.take_stock(colony, construct.REPAIR_PACK, 1)
    if n < 1 then
      colony.claimed[site.key] = nil
      return false
    end
    carry[1] = {item = construct.REPAIR_PACK, count = n}
    got = n
  end
  if got <= 0 then
    colony.claimed[site.key] = nil
    return false
  end
  storage.unit_state[un] = {colony_id = colony.id, job = "construct", state = "to_construct",
    kind = site.kind, site = site.target, site_key = site.key, carry = carry}
  set_label(e, M.LABELS.construct)
  local dest_target = site.target
  local dest_rad = 2
  if site.kind == "build" and site.target.valid then
    local aside = aside_from(site.target, e.position)
    dest_target = site.target.surface.find_non_colliding_position("colony-colonist", aside, 2, 0.5) or aside
    dest_rad = 1
  end
  go(e, dest_target, dest_rad)
  return true
end
M.start_construct = start_construct

local function start_trip(colony, un, hut, is_overflow)
  local e = colony.colonists[un]
  -- The colonist's house (or the hall when they have none) breaks ties between equally close sites (#93).
  local home = colony_mod.house_of_colonist(colony, un)
  local site, quota_item, target_ore = find_site(colony, e, hut, is_overflow, home and home.position)
  if not site then
    hut.workers[un] = nil
    if quota_item then
      if e and e.valid and not is_overflow then popup(e.surface, e.position, {"colony-message.quota-reached", item_name(quota_item)}) end
    else
      -- A Forester's Hut with an empty chest has nothing to plant *with*: that is a supply problem, not a
      -- missing site, and its own status line already says so (#97).
      if not (hut.job == "forest" and not forest_ready(hut)) then
        colony.no_site[hut.entity.unit_number] = game.tick + 600
      end
    end
    return false
  end
  -- Resources are shared; trees/patches/plots are not; an animal is claimed by unit_number because its
  -- position moves under our feet. `site_key` is written only for the jobs that actually claim something,
  -- because construct_scan rebuilds the claim set from it.
  if hut.job == "forest" then
    -- A planting spot claims itself by position (#97): the walk is to the hole, so the trip is a normal
    -- to_site trip with a position instead of an entity, and the claim keeps two foresters off one hole.
    local pk = plant_key(site)
    colony.claimed[pk] = true
    storage.unit_state[un] = {colony_id = colony.id, job = "forest", hut = hut, state = "to_site",
      site = site, site_key = pk, overflow = is_overflow}
    set_label(e, M.LABELS.forest .. (colony_mod.is_inspired(colony, un) and " ★" or "")
      .. (colony_mod.is_sick(un) and " 🤒" or ""))
    go(e, site, M.PLANT_REACH)
    return true
  end
  if hut.job == "hunt" then
    colony.claimed["boar:" .. site.unit_number] = true
  elseif hut.job ~= "mine" and hut.job ~= "fish" and hut.job ~= "preserve" and hut.job ~= "research"
      and hut.job ~= "heal" and hut.job ~= "guard" then
    colony.claimed[key(site)] = true
  end
  if hut.job == "guard" then
    -- Anchored at the tower: no site to reach, no claim needed, the post is the building.
    storage.unit_state[un] = {colony_id = colony.id, job = "guard", hut = hut, state = "to_tower"}
    set_label(e, M.LABELS.guard, true)
    go(e, door_point(e.surface, hut.entity) or hut.entity.position, 0.5)
    return true
  end
  if hut.job == "hunt" then
    storage.unit_state[un] = {colony_id = colony.id, job = "hunt", hut = hut, state = "hunting", site = site,
      site_key = "boar:" .. site.unit_number, attempts = 0, overflow = is_overflow}
    set_label(e, M.LABELS.hunt)
    M.command_attack(e, site)
    return true
  end
  storage.unit_state[un] = {colony_id = colony.id, job = hut.job, hut = hut, state = "to_site", site = site,
    site_key = CLAIM_JOB[hut.job] and key(site) or nil, ore = target_ore, overflow = is_overflow}
  set_label(e, M.LABELS[hut.job] .. (colony_mod.is_inspired(colony, un) and " ★" or "")
    .. (colony_mod.is_sick(un) and " 🤒" or ""))
  go(e, site, site_radius(site))
  return true
end
M.start_trip = start_trip

local function idle(colony, un, e)
  -- A surplus colonist re-runs the whole job matrix on every retry and almost always finds nothing, which
  -- was most of the colony's Lua time in the #22 benchmark. Each fruitless retry waits a little longer; any
  -- real assignment replaces this state and starts over, and a hut, priority or target change wakes the town
  -- through reassign_workforce regardless of the timer.
  local prev = storage.unit_state[un]
  if prev and prev.carry then M.release(prev) end
  -- (a trailer's speed penalty is lifted by return_trailer, inside that release)
  -- A young colony stays snappy (its few idle colonists must notice new work quickly); only a big town backs off.
  local pop = colony_mod.live_colonists(colony)
  local cap = math.min(1 + math.floor(pop / M.RETRY_BACKOFF_POP), M.RETRY_BACKOFF_MAX)
  local misses = math.min((prev and prev.state == "idle" and prev.misses or 0) + 1, cap)
  -- Every fruitless assign re-schedules a retry, and the old pending entries cannot be cancelled, so the same
  -- colonist used to accumulate them: the bench town settled at ~12 retries a tick for 500 colonists instead of
  -- ~0.7 (#22). Stamp each schedule and let only the newest one through.
  local seq = ((prev and prev.retry_seq) or 0) + 1
  storage.unit_state[un] = {colony_id = colony.id, state = "idle", misses = misses, retry_seq = seq}
  set_label(e, "idle")
  show_carry(e)
  local retry_period = (pop <= 5) and 60 or M.RETRY_TICKS
  local jitter = (pop <= 5) and ((un * 11) % 60) or ((un * 37) % 240)
  scheduler.after(retry_period * misses + jitter, "work.retry", {un = un, seq = seq})
end
M.idle = idle

-- Start a haul trip if there is one; returns true when the colonist is on its way.
-- Take a task's load and build the hauler state that delivers it: (state table, destination), or nil.
local function haul_trip(colony, task)
  local taken, inflight_target = take_load(colony, task)
  if not taken then return nil end
  -- Where the load physically is: picked up at source, or fallback to colony hall.
  local pickup = colony.hall.position
  if task.source and task.source.entity and task.source.entity.valid then
    pickup = task.source.entity.position
  elseif task.kind == "collect" then
    local src = task.machine or task.hut or task.crate or task.pan or task.well or task.bin
    if src and src.entity and src.entity.valid then pickup = src.entity.position end
  end

  local dest, state, dest_entity
  if task.kind == "collect" then
    dest_entity = task.target and task.target.entity
    dest = (dest_entity and dest_entity.valid and dest_entity.position) or colony.hall.position
    state = "to_hall"
  elseif task.kind == "compost" then
    local bin_obj = task.bin or (task.target and (task.target.bin or task.target))
    dest_entity = bin_obj and bin_obj.entity
    dest = (dest_entity and dest_entity.valid and dest_entity.position) or colony.hall.position
    state = "to_bin"
  else -- direct or supply
    local tgt_obj = task.target or task.house or task.machine or task.crate or task.pool or task.tavern or task.canteen or task.hut or task.armory
    dest_entity = tgt_obj and tgt_obj.entity
    dest = (dest_entity and dest_entity.valid and dest_entity.position) or colony.hall.position
    state = "to_house"
  end

  local bin_obj = task.bin or (task.kind == "compost" and (task.target and (task.target.bin or task.target))) or nil
  local target_obj = inflight_target or (task.target and (task.target.house or task.target.machine or task.target.crate or task.target.pool or task.target.tavern or task.target.canteen or task.target.hut or task.target.armory or (task.kind ~= "collect" and task.target))) or (task.kind == "collect" and task.machine or nil)

  return {colony_id = colony.id, job = "haul", state = state, bin = bin_obj,
    target = target_obj, inflight_target = inflight_target, dest_entity = dest_entity,
    carry = taken, pickup = {x = pickup.x, y = pickup.y}, dest = dest}, dest
end

M.PICKUP_SKIP = 4   -- tiles: a hauler already this close to the load does not make a separate pickup walk

-- Send a hauler (or truck) on its trip: to the pickup first, then the destination. The load is claimed when the
-- trip starts (so two haulers never count the same items), but it only shows on the carrier once it is
-- collected, and the carrier really walks there: distance to the source costs time, which is what trucks and
-- forward stockpiles are for.
local function set_off(e, st)
  local p = st.pickup
  if p and dist2(e.position, p) > M.PICKUP_SKIP * M.PICKUP_SKIP then
    st.next_state, st.state = st.state, "to_pickup"
    go(e, p, 2.5)
  else
    st.pickup = nil
    go(e, st.dest, 3)
  end
end

local function start_haul(colony, un, e, task, label)
  if not task then return false end
  local st = haul_trip(colony, task)
  if not st then return false end
  storage.unit_state[un] = st
  set_label(e, label or "hauler")
  set_off(e, st)
  return true
end
M.start_haul = start_haul

-- Motor Pool trucks (#60) --------------------------------------------------------------------------
-- A car cannot be driven by a unit, so the hauler does not sit in a `car`: it walks to the pool, waits inside it
-- (teleported onto the pool under a stop order, labelled "driving"), and a `colony-truck` unit does the trip in its
-- place. The truck is a hauler with a bigger load and a faster walk. It keeps taking big loads until its fuel is
-- spent or there is nothing big left to move, then drives back, the car goes back on the pool's floor, and the
-- hauler steps out where the truck stopped.
M.POOL_REACH = 48    -- a hauler only detours to a pool this close (tiles)

-- The nearest pool within reach that has a car and fuel, or nil.
local function dispatch_pool(colony, pos)
  local best, best_d
  for _, p in ipairs(colony_mod.pool_list(colony)) do
    local d = dist2(p.entity.position, pos)
    local contents = chest_contents(p.entity) or {}
    if d <= M.POOL_REACH * M.POOL_REACH and (not best_d or d < best_d)
        and (motor.can_dispatch(contents) or ((contents[motor.CAR] or 0) > 0 and (p.tank or 0) > 0)) then
      best, best_d = p, d
    end
  end
  return best
end

-- Put a checked-out car back: on the pool's floor, or in colony stock when the pool is gone or full.
local function return_car(colony, pool)
  if pool and pool.entity.valid and pool.entity.insert{name = motor.CAR, count = 1} > 0 then return end
  return_to_hall(colony, {{item = motor.CAR, count = 1}})
end

-- Is the haul this colonist was about to make big enough for a truck? `task.load` is already capped at one
-- colonist's hands, so a full hand-load with more still wanted is the signal.
local function wants_truck(task)
  return task and haul_plan.total(task.load) >= M.CARRY_CAP and motor.worth_truck(haul_plan.deficit(task))
end

-- Send a hauler to the pool to check a car out. The car and the truck-sized load are both claimed now, exactly
-- as a hauler on foot claims its load when it sets off: otherwise the walkers empty the source 20 at a time
-- while the driver is still on the way to the pool, and the truck comes out to nothing (the m1_motor spike).
local function start_drive(colony, un, e, task)
  if not (next(colony.pools or {}) and wants_truck(task)) then return false end
  local pool = dispatch_pool(colony, e.position)
  if not pool then return false end
  local big = find_haul_task(colony, motor.CAPACITY, e.position)
  if not (big and motor.worth_truck(haul_plan.total(big.load))) then return false end
  if pool.entity.remove_item{name = motor.CAR, count = 1} < 1 then return false end
  local trip, dest = haul_trip(colony, big)
  if not trip then return_car(colony, pool); return false end
  storage.unit_state[un] = {colony_id = colony.id, job = "haul", state = "to_pool", pool = pool, car = true,
    carry = trip.carry, inflight_target = trip.inflight_target, trip = trip, dest = dest}
  set_label(e, "hauler → motor pool")
  go(e, pool.entity.position, 3)
  return true
end
M.start_drive = start_drive

-- Haul Station + Wooden Trailer (#94) --------------------------------------------------------------------
-- Cheap bulk hauling before the Motor Pool: a hauler checks a trailer out of the nearest station in reach
-- (like a car from a pool) for one 3x hand-load on foot, then returns it at delivery. The trailer itself is
-- bookkeeping (no unit, no new pathing): the load is claimed at checkout so two haulers never count the same
-- items, and the engine walks the colonist as usual. A trailer wears like a tool and breaks after
-- trailer.USES trips; the station's wear counts trips since the last replacement.

-- The nearest station (crate record) within reach holding a trailer, or nil. Pure choice lives in trailer.nearest.
local function dispatch_station(colony, pos)
  local recs = colony_mod.station_list(colony)
  local view = {}
  for i, c in ipairs(recs) do
    view[i] = {pos = c.entity.position, trailers = c.entity.get_item_count(trailer.TRAILER_ITEM), key = c.entity.unit_number}
  end
  local idx = trailer.nearest(view, pos)
  return idx and recs[idx] or nil
end

local function set_speed(e, mult)
  local ok, cur = pcall(function() return e.speed end)
  if not (ok and cur and cur > 0) then return nil end
  pcall(function() e.speed = cur * mult end)
  return cur
end

local function slow_for_trailer(e, st)
  local prev = set_speed(e, trailer.SPEED)
  if prev then st.trailer_speed = prev end
end

local function restore_speed(e, st)
  if st.trailer_speed and e and e.valid then
    pcall(function() e.speed = st.trailer_speed end)
  end
end

-- Put a checked-out trailer back: wear it, destroy it when worn out, else back on the station's floor (or in
-- colony stock when the station is gone or full). No-op unless the trip actually held a trailer.
-- The speed penalty also comes off here, because this is the one place every trip ends - delivery, aborted path,
-- night, a hut that vanished. Restoring it only on the delivery paths left a colonist that gave up mid-trip
-- walking at trailer speed for the rest of its life, and `idle` cannot fix it: the penalty lived on the state
-- that was just replaced.
local function return_trailer(colony, st, e)
  if not (st and st.trailer) then return end
  e = (e and e.valid) and e or (st.un and colony.colonists and colony.colonists[st.un]) or nil
  restore_speed(e, st)
  st.trailer_speed = nil
  local station = st.trailer_station
  st.trailer, st.trailer_station = nil, nil
  if station then
    station.trailers_out = math.max(0, (station.trailers_out or 0) - 1)
    local wear, broke = trailer.wear(station.trailer_wear or 0)
    station.trailer_wear = wear
    if broke then
      if e and e.valid then popup(e.surface, e.position, "💥") end
      return
    end
    if station.entity.valid and station.entity.insert{name = trailer.TRAILER_ITEM, count = 1} > 0 then return end
  end
  return_to_hall(colony, {{item = trailer.TRAILER_ITEM, count = 1}})
end

-- Send a hauler out with a trailer. The trailer and the trailer-sized load are both claimed now, exactly as a
-- hauler on foot claims its load: otherwise walkers empty the source while the trailer driver is on the way.
local function start_haul_trailer(colony, un, e, task)
  if not (task and trailer.worth_trailer(haul_plan.deficit(task))) then return false end
  local station = dispatch_station(colony, e.position)
  if not station then return false end
  local big = find_haul_task(colony, trailer.CAPACITY, e.position)
  if not (big and trailer.worth_trailer(haul_plan.total(big.load))) then return false end
  if station.entity.remove_item{name = trailer.TRAILER_ITEM, count = 1} < 1 then return false end
  station.trailers_out = (station.trailers_out or 0) + 1
  local trip = haul_trip(colony, big)
  if not trip then
    station.trailers_out = math.max(0, (station.trailers_out or 0) - 1)
    station.entity.insert{name = trailer.TRAILER_ITEM, count = 1}
    return false
  end
  trip.trailer, trip.trailer_station, trip.un = true, station, un
  slow_for_trailer(e, trip)
  storage.unit_state[un] = trip
  set_label(e, "hauler + trailer")
  set_off(e, trip)
  return true
end
M.start_haul_trailer = start_haul_trailer

-- Burn one fuel item from the pool. Returns the trips it bought, or nil when the pool is dry. Trips a parked
-- truck had left (`pool.tank`) are used first, so fuel already burnt is never thrown away.
local function burn_fuel(pool)
  if not (pool and pool.entity.valid) then return nil end
  if (pool.tank or 0) > 0 then
    local trips = pool.tank
    pool.tank = nil
    return trips
  end
  local fuel, trips = motor.refuel(chest_contents(pool.entity) or {})
  if not fuel or pool.entity.remove_item{name = fuel, count = 1} < 1 then return nil end
  return trips
end

-- The hauler arrived at the pool: fuel up, bring the truck out, and wait inside.
local function board(colony, un, e, st)
  local pool = st.pool
  local trips = burn_fuel(pool)
  local pos = trips and e.surface.find_non_colliding_position("colony-truck", pool.entity.position, 8, 0.5)
  local truck = pos and e.surface.create_entity{name = "colony-truck", position = pos, force = e.force}
  if not truck then
    if trips then pool.tank = (pool.tank or 0) + trips end   -- nowhere to put the truck: keep the fuel
    return false                                        -- the caller releases the car and the load
  end
  script.register_on_object_destroyed(truck)
  storage.trucks[truck.unit_number] = {entity = truck, colony_id = colony.id, driver = un, pool = pool, trips = trips - 1}
  storage.unit_state[truck.unit_number] = st.trip      -- the load the driver claimed at checkout rides in the truck
  storage.unit_state[un] = {colony_id = colony.id, job = "haul", state = "driving", truck = truck.unit_number}
  -- `LuaEntity.active` is read-only in 2.0, so the driver is parked with a stop order instead: it waits on the
  -- pool, and the next command (release_driver -> assign) replaces it.
  e.teleport(pool.entity.position)
  e.commandable.set_command{type = defines.command.stop, ticks_to_wait = 4294967295, distraction = defines.distraction.none}
  set_label(e, "driving 🚚")
  show_carry(e)
  popup(e.surface, pos, "🚚")
  set_label(truck, "truck 🚚")
  set_off(truck, st.trip)
  return true
end

-- The driver climbs out next to wherever the truck stopped and goes back to the job matrix.
local function release_driver(colony, t, pos)
  local d = colony.colonists[t.driver]
  if not (d and d.valid) then return end
  local spot = d.surface.find_non_colliding_position("colony-colonist", pos, 8, 0.5)
  if spot then d.teleport(spot) end
  storage.unit_state[t.driver] = {colony_id = colony.id, state = "idle"}
  M.assign(colony, t.driver)
end

local function park(colony, tun)
  local t = storage.trucks[tun]
  if not t then return end
  storage.trucks[tun], storage.unit_state[tun] = nil, nil
  local e = t.entity
  local pos = e.valid and e.position or (t.pool.entity.valid and t.pool.entity.position) or colony.hall.position
  return_car(colony, t.pool)
  if t.pool.entity.valid and (t.trips or 0) > 0 then t.pool.tank = (t.pool.tank or 0) + t.trips end
  if e.valid then e.destroy() end
  release_driver(colony, t, pos)
end
M.park = park

local function send_home(colony, tun, e)
  local t = storage.trucks[tun]
  local dest = (t.pool.entity.valid and t.pool.entity) or colony.hall
  storage.unit_state[tun] = {colony_id = colony.id, job = "haul", state = "to_park"}
  set_label(e, "truck → motor pool")
  go(e, dest.position, 4)
end

-- A truck's own assignment: another big load while it has fuel, a driver and daylight; otherwise home.
local function assign_truck(colony, tun)
  local t = storage.trucks[tun]
  local e = t.entity
  if not e.valid then storage.trucks[tun] = nil; return end
  local driver = colony.colonists[t.driver]
  if not (driver and driver.valid) or M.is_sleep_time(e.surface) or t.trips <= 0 then
    return send_home(colony, tun, e)
  end
  local task = find_haul_task(colony, motor.CAPACITY, e.position)
  if task and motor.worth_truck(haul_plan.total(task.load)) and start_haul(colony, tun, e, task, "truck 🚚") then
    t.trips = t.trips - 1
    return
  end
  send_home(colony, tun, e)
end
M.assign_truck = assign_truck

-- Back at the pool: refuel and go again if the tank is what stopped it, otherwise park.
local function truck_home(colony, tun)
  local t = storage.trucks[tun]
  if not t then return end
  local driver = colony.colonists[t.driver]
  if t.trips <= 0 and driver and driver.valid and t.entity.valid and not M.is_sleep_time(t.entity.surface) then
    local task = find_haul_task(colony, motor.CAPACITY, t.entity.position)
    local trips = task and motor.worth_truck(haul_plan.total(task.load)) and burn_fuel(t.pool)
    if trips then
      t.trips = trips
      return assign_truck(colony, tun)
    end
  end
  park(colony, tun)
end

-- Passenger rail (#49): send a colonist to a platform to wait for a train out. Its current trip is abandoned
-- (carried goods go home, its hut seat frees up); the train itself is handled in scripts/transit.lua.
-- `extra` = more fields for the rider's state (commuters, #50: `commute`, or `home` + `wait_since`), `label` its tag.
function M.send_to_platform(colony, un, platform, extra, label)
  local e = colony.colonists[un]
  if not (e and e.valid and platform.entity.valid) then return false end
  local st = storage.unit_state[un]
  if st then
    if st.hut and st.hut.workers then st.hut.workers[un] = nil end
    M.release(st)
  end
  local nst = {colony_id = colony.id, job = "travel", state = "to_platform", platform = platform}
  for k, v in pairs(extra or {}) do nst[k] = v end
  storage.unit_state[un] = nst
  set_label(e, label or "leaving by train 🚉")
  go(e, platform.entity.position, 2.5)
  return true
end

-- Civil defence (#61, scripts/shelter.lua): run for `shelter` (a house or the Town Hall) and wait there.
function M.send_to_shelter(colony, un, shelter)
  local e = colony.colonists[un]
  if not (e and e.valid and shelter and shelter.valid) then return false end
  local st = storage.unit_state[un]
  local job = st and st.job
  if st then
    if st.hut and st.hut.workers then st.hut.workers[un] = nil end
    M.release(st)
  end
  local from = st and st.fled_from or {x = e.position.x, y = e.position.y}
  storage.unit_state[un] = {colony_id = colony.id, job = job or "idle", state = "to_shelter", shelter = shelter, fled_from = from}
  set_label(e, "taking shelter 🛡")
  go(e, shelter, 2)
  return true
end

-- The alarm is over: come out (vulnerable again) and go back to work.
function M.leave_shelter(colony, un)
  local e = colony.colonists[un]
  local st = storage.unit_state[un]
  if e and e.valid then e.destructible = true end
  if st then st.state, st.shelter, st.fled_from = "idle", nil, nil end
  M.assign(colony, un)
end

-- Set by scripts/shelter.lua: sends a colonist standing inside an alarm to shelter, true if it did.
M.take_cover = nil

function M.is_sleep_time(surface)
  if not surface or surface.freeze_daytime or not surface.daytime then return false end
  local d = surface.daytime
  return d >= 0.40 and d <= 0.60
end

-- Huts of one role that still have a free slot, least-staffed first (see labour.spread).
-- Breaks ties by proximity to colonist's house (#expectation: work close to home).
local function candidates_for(slot_list, job, home_pos)
  local out = {}
  for _, sl in ipairs(slot_list) do
    if sl.job == job then out[#out + 1] = sl end
  end
  local sorted = labour.spread(out)
  if home_pos and #sorted > 1 then
    table.sort(sorted, function(a, b)
      if a.workers ~= b.workers then return a.workers < b.workers end
      return dist2(a.hut.entity.position, home_pos) < dist2(b.hut.entity.position, home_pos)
    end)
  end
  return sorted
end
M.candidates_for = candidates_for

function M.assign(colony, un)
  if storage.trucks and storage.trucks[un] then return M.assign_truck(colony, un) end
  local e = colony.colonists[un]
  if not (e and e.valid and colony.hall.valid) then return end
  local st = storage.unit_state[un]
  -- A Command Whistle order (#58) owns the unit until its lease ends; scripts/command.lua hands it back.
  -- This must precede the shelter check below: an alarm must not pull a commanded colonist indoors.
  -- M3 patrol (#57): an autonomous patrol is the same kind of lease (state "patrolling"/"patrol-engage"),
  -- owned by scripts/patrol.lua. A stale assign must not wipe a live route; nightfall/lease expiry ends it.
  if st and (st.state == "commanded" or st.state == "patrolling" or st.state == "patrol-engage") then return end
  -- Waiting inside a Motor Pool while its truck works: the truck decides when the shift ends.
  if st and st.state == "driving" and storage.trucks and storage.trucks[st.truck] then return end
  -- Bound for (or waiting at) a Passenger Platform: the next train decides (scripts/transit.lua).
  -- A returning tourist keeps its markers until tourism cleans it up, even if the platform is gone.
  if st and (st.state == "to_platform" or st.state == "waiting_train")
      and (st.tourist_return or (st.platform and st.platform.entity.valid)) then
    return
  end
  -- Visiting tourist (#51): tourism owns the stay and the return trip.
  if st and st.state == "visiting" then return end
  -- Sheltering from enemies: the alarm decides when it is over (scripts/shelter.lua).
  if st and (st.state == "to_shelter" or st.state == "sheltered") and st.fled_from
      and alarm.covers(colony.alarms, st.fled_from) then return end
  if M.take_cover and colony.alarms and #colony.alarms > 0 and M.take_cover(colony, un, e) then return end
  if st and st.state == "sheltered" then e.destructible = true end   -- its alarm is gone: out and back to work

  local lock = colony.locks and colony.locks[un]
  -- Colonists actively delivering or constructing must NOT have their state wiped by an asynchronous assignment!
  -- M3 militia hold/idle states are deliberately NOT in this list: a stale assign must still reach the night
  -- block below (a militia goes to bed like a guard), and a daytime one reaches the militia delegation, whose
  -- adapter returns early when the unit is already on duty. Active fights are protected during the day while
  -- still locked to the same job, but night assignments must be able to send fighters to bed.
  local sleep_time = M.is_sleep_time(e.surface)
  if st and (st.state == "to_construct" or st.state == "building" or st.state == "repairing"
      or st.state == "to_pickup" or st.state == "to_house" or st.state == "to_hut" or st.state == "to_machine"
      or st.state == "to_crate" or st.state == "to_pool" or st.state == "to_tavern"
      or st.state == "to_bin" or st.state == "to_hall" or st.state == "to_site" or st.state == "working"
      or st.state == "hunting"
      or (st.state == "guarding-fight" and not sleep_time)
      or (st.job == "militia" and st.state == "militia-fight" and lock == "militia" and not sleep_time)) then
    return
  end
  if st and st.carry then M.release(st) end

  -- M3 militia (#55): unlocking a militia (or switching its lock to another job) must hand it back to the
  -- civilian workforce, with its pure-data gear returned to the hall. Do this BEFORE the night block so the
  -- player's change takes effect immediately instead of waiting for morning.
  if lock ~= "militia" and st and st.job == "militia" and e.name == "colony-militia" then
    if militia_mod then
      local nun = militia_mod.demobilize(colony, un, e, st)
      if nun then return end   -- demobilize re-assigns the new civilian under the current lock
    end
  end

  -- Night time: colonists return to their house to sleep. Children (#88) sleep with the household too.
  if M.is_sleep_time(e.surface) then
    if st and (st.state == "sleeping" or st.state == "to_bed") and st.house and st.house.valid then return end
    if st then
      if st.hut and st.hut.workers then st.hut.workers[un] = nil end
      st.hut = nil
      M.release(st)
    end
    local house = colony_mod.house_of_colonist(colony, un)
    if house and house.valid then
      storage.unit_state[un] = {colony_id = colony.id, job = is_child(un) and "child" or (st and st.job) or lock or "idle", state = "to_bed", house = house,
        gear = st and st.gear}   -- M3: militia gear is pure data; keep it through the night (#55)
      M.set_label(e, "going to bed 🏠", true)
      local dp = M.door_point(e.surface, house) or house.position
      if dist2(e.position, dp) <= 1.0 or dist2(e.position, house.position) <= 1.0 then
        storage.unit_state[un].state = "sleeping"
        e.teleport(house.position)
        e.destructible = false
        e.commandable.set_command{type = defines.command.stop, ticks_to_wait = 4294967295, distraction = defines.distraction.none}
        clear_label(un)
        clear_carry_sprite(un)
        popup(house.surface, house.position, "💤")
        scheduler.after(180 + (un * 13) % 120, "work.sleep_check", {un = un})
        return
      end
      M.go(e, dp, 0.5)
      return
    end
    if is_child(un) then
      if not e.destructible then e.destructible = true end
      storage.unit_state[un] = {colony_id = colony.id, job = "child", state = "child"}
      M.set_label(e, "child", true)
      clear_carry_sprite(un)
      return
    end
    if not e.destructible then e.destructible = true end
    clear_carry_sprite(un)
  else
    if not e.destructible then e.destructible = true end
    local house = colony_mod.house_of_colonist(colony, un)
    if house and house.valid and dist2(e.position, house.position) < 0.25 then
      local out_pos = door_point(e.surface, house)
      if out_pos then e.teleport(out_pos) end
    end
    if is_child(un) then
      -- A child is not part of the workforce: it stays by the house until grown, so no job, no retry timer.
      storage.unit_state[un] = {colony_id = colony.id, job = "child", state = "child"}
      M.set_label(e, "child", true)
      return
    end
  end

  -- M3 militia (#55): only the player's CURRENT lock decides militia duty (review finding 3: the job must
  -- not be sticky). This sits AFTER the night block so a militia with a house goes to bed like a guard and is
  -- re-posted in the morning; unlocking is handled above, before the night block.
  if lock == "militia" then
    if militia_mod then return militia_mod.assign(colony, un, e, st) end
  end

  local pop = math.max(colony_mod.live_colonists(colony) - 1, 0)
  local missing_set

  -- Keep the current post while its hut stands, still holds a slot for us and matches the player's lock.
  -- This is the common case by far, and it is what keeps assignment cheap (#22 re-measured it): a colonist that
  -- simply finishes a trip and goes back to the same hut never rebuilds the job matrix or the haul list.
  local prev_hut = st and st.hut
  if prev_hut then
    local capped = not lock and (colony_mod.headcount_capped(colony, prev_hut.job) or not jobs.enabled(colony.priority, prev_hut.job) or (not st.overflow and M.hut_quota_met(colony, prev_hut)))
    -- A harvester leaves its post when another resource is missing, or (small towns only: it rebuilds the haul
    -- list) when deliveries are waiting and the town is short of haulers. The switch check below is the O(n)
    -- part, so it only runs for harvesters, which are the only jobs that hold a site.
    local should_switch = false
    if not lock and HARVEST_JOB[prev_hut.job] then
      missing_set = M.colony_missing_jobs(colony)
      local mates = 0
      for _ in pairs(prev_hut.workers or {}) do mates = mates + 1 end
      -- Never strip a hut of its last worker for another resource (see work_plan.choose).
      -- Hunger priority (#expectation): if there is no food in the colony, food roles come first.
      -- A harvester on a non-food job (wood/ore) switches to food if the town is starving.
      local starving = colony_mod.total_food(colony) == 0
      if starving and not FOOD_JOB[prev_hut.job] then
        should_switch = true
      elseif next(missing_set) and (st.overflow or not missing_set[prev_hut.job] or mates >= 2) then
        -- Another role is short, and leaving will not empty this hut: switch. Keeping the post is only
        -- mandatory when this hut's own resource is the missing one.
        should_switch = true
      elseif pop < M.SMALL_TOWN then
        local task, backlog = M.find_haul_task(colony, nil, e.position)
        local counts = task and M.job_counts(colony)
        local haul_wanted = task and (headcount.target(colony.job_targets, "haul") or work_plan.haul_target(math.max(pop, 1), backlog))
        -- Only a substantial delivery pulls a productive harvester off their hut: a one-item top-up can
        -- wait for a real hauler, and the woodcutter should keep cutting wood the colony still needs.
        if task and haul_plan.total(task.load) >= M.HAUL_SWITCH_MIN
            and (counts.haul or 0) < haul_wanted then should_switch = true end
      end
      if not should_switch and (construct_open(colony) or 0) > 0 and (M.job_counts(colony).construct or 0) == 0 and mates >= 2 then
        should_switch = true
      end
    end
    if not capped and not should_switch and prev_hut.entity and prev_hut.entity.valid and prev_hut.workers and prev_hut.workers[un]
        and (not lock or lock == prev_hut.job) then
      local _, _, allowed, workers = M.hut_info(prev_hut)
      if workers <= allowed then
        if prev_hut.job == "guard" and st and (st.state == "guarding" or st.state == "to_tower") then return end
        if M.start_trip(colony, un, prev_hut, st.overflow) then return end
      end
    end
    if prev_hut.workers then prev_hut.workers[un] = nil end
  end

  local counts = M.job_counts(colony)
  if st and st.job then counts[st.job] = math.max((counts[st.job] or 1) - 1, 0) end
  local slots, capacity, slot_list, hut_count = M.job_slots(colony)
  local task, backlog = M.find_haul_task(colony, nil, e.position)
  local missing_list = M.colony_missing_list(colony)

  local target = math.max(colony_mod.live_colonists(colony) * colony_mod.FOOD_PER_COLONIST * colony_mod.TARGET_STOCK_INTERVALS, 1)
  local choose_state = {
    food_ratio = colony_mod.total_food(colony) / target,
    counts = counts,
    slots = slots,
    capacity = capacity,
    hut_count = hut_count,
    pop = pop,
    haul = task ~= nil,
    backlog = backlog,
    priority = colony.priority,
    targets = colony.job_targets,
    missing = missing_list,  -- ordered rows {job=, rank=, demand=}, best material first (#91)
    cursor = colony.harvest_cursor or 0,
  }

  for attempt = 1, 2 do
    local job
    if lock then
      job = lock
    else
      job = work_plan.choose(choose_state)
      if job and (job == "chop" or job == "mine" or job == "forage" or job == "farm" or job == "hunt" or job == "fish") then
        colony.harvest_cursor = ((colony.harvest_cursor or 0) + 1) % 1000000
      end
    end

    if not job then
      if not lock then
        local overflow_slots = {}
        for _, h in ipairs(hut_list(colony)) do
          if HARVEST_JOB[h.job] and (colony.no_site[h.entity.unit_number] or 0) <= game.tick
              and colony_mod.hut_overflow_allowed(colony, h) then
            local _, _, allowed, workers = M.hut_info(h)
            if workers < allowed then
              overflow_slots[h.job] = (overflow_slots[h.job] or 0) + (allowed - workers)
            end
          end
        end
        local overflow_job = work_plan.choose_overflow{
          overflow_slots = overflow_slots,
          counts = counts,
          priority = colony.priority,
          cursor = colony.harvest_cursor or 0,
        }
        if overflow_job then
          local house = colony_mod.house_of_colonist(colony, un)
          local home_pos = house and house.valid and house.position or e.position
          local candidate_huts = M.candidates_for(slot_list, overflow_job, home_pos)
          for _, sl in ipairs(candidate_huts) do
            if colony_mod.hut_overflow_allowed(colony, sl.hut) then
              sl.hut.workers[un] = true
              if M.start_trip(colony, un, sl.hut, true) then
                colony.harvest_cursor = ((colony.harvest_cursor or 0) + 1) % 1000000
                return
              end
            end
          end
        end
      end
      M.idle(colony, un, e)
      return
    end
    if job == "haul" then
      if M.start_drive(colony, un, e, task) then return end
      if M.start_haul_trailer(colony, un, e, task) then return end
      if M.start_haul(colony, un, e, task) then return end
      if attempt == 1 and not lock then
        choose_state.haul = false
      else
        M.idle(colony, un, e); return
      end
    elseif job == "construct" then
      if M.start_construct(colony, un, e) then return end
      if attempt == 1 and not lock then
        slots.construct = 0
        choose_state.slots = slots
      else
        M.idle(colony, un, e); return
      end
    else
      local house = colony_mod.house_of_colonist(colony, un)
      local home_pos = house and house.valid and house.position or e.position
      local candidate_huts = M.candidates_for(slot_list, job, home_pos)
      for _, sl in ipairs(candidate_huts) do
        sl.hut.workers[un] = true
        if M.start_trip(colony, un, sl.hut) then return end
      end
      -- Every candidate for this job failed (no site / missing inputs / quota met): retry once with other roles,
      -- then stand down. Nothing started by the time we get here, so there is no trip to undo.
      if attempt == 1 and not lock then
        slots[job] = 0
        choose_state.slots = slots
      else
        M.idle(colony, un, e)
        return
      end
    end
  end
end

-- Aborted trip: release reservations, claims and carried goods.
function M.release(st)
  if not st then return end
  st.eva_repair = nil   -- #69: a whistle/abort cancels the EVA trip; the finish timer becomes a no-op
  local colony = storage.colonies[st.colony_id]
  if colony and st.trailer then return_trailer(colony, st) end
  if colony and st.car then return_car(colony, st.pool); st.car = nil end
  if colony and st.site_key and CLAIM_JOB[st.job] then colony.claimed[st.site_key] = nil end
  if st.carry and colony then
    if st.inflight_target and st.inflight_target.inflight then
      for _, s in ipairs(st.carry) do
        st.inflight_target.inflight[s.item] = math.max((st.inflight_target.inflight[s.item] or 0) - s.count, 0)
      end
    end
    return_to_hall(colony, st.carry)
    st.carry = nil
  end
  if st.job == "research" and st.hut and st.hut.entity and st.hut.entity.valid then
    local def = labour.HUTS[st.hut.entity.name]
    update_lab_status(st.hut.entity, worker_count(st.hut), def and def.capacity or 2)
  end
  st.state = "idle"
end

scheduler.register("garrison.scan", function(d)
  local st = storage.unit_state[d.un]
  if not (st and st.job == "guard" and st.state == "guarding") then return end
  local colony = storage.colonies[st.colony_id]
  if not colony then return end
  local tower = st.hut and st.hut.entity
  if not (tower and tower.valid) then M.assign(colony, d.un); return end   -- tower mined: back to work
  -- The post must still be legitimate: crewed up to the rifles actually in the tower (limit lowered or a rifle
  -- broke). Releasing here is what keeps a garrison from outliving its weapons.
  local _, _, allowed, workers = M.hut_info(st.hut)
  if allowed <= 0 or workers > allowed or not (st.hut.workers and st.hut.workers[d.un]) then
    M.assign(colony, d.un)
    return
  end
  -- Off duty at night like everyone else (#86); the morning assignment re-posts them.
  if M.is_sleep_time(tower.surface) then M.assign(colony, d.un); return end
  local surface, tp, r = tower.surface, tower.position, garrison.RANGE
  local list = {}
  for _, en in ipairs(surface.find_entities_filtered{type = "unit", force = "enemy",
      area = {{tp.x - r, tp.y - r}, {tp.x + r, tp.y + r}}}) do
    if en.valid then list[#list + 1] = {unit_number = en.unit_number, position = en.position, entity = en} end
  end
  local pick = garrison.nearest(list, tp, r)
  local e2 = unit_entity(colony, d.un)
  if pick and e2 and e2.valid then
    st.site, st.state, st.engaged, st.attempts = pick.entity, "guarding-fight", {un = pick.unit_number}, 1
    M.command_attack(e2, pick.entity)
    return
  end
  scheduler.after(garrison.CHECK_TICKS + (d.un * 29) % 120, "garrison.scan", {un = d.un})
end)

scheduler.register("work.retry", function(d)
  local st = storage.unit_state[d.un]
  -- Retries are only ever scheduled for an idle colonist. A second retry landing in the same tick as a first
  -- must not reassign a colonist that just set off on a trip: that drops the load it already picked up (#56).
  if not (st and st.state == "idle") then return end
  -- Only the newest retry a colonist scheduled counts: `idle` adds one per fruitless assign and the older
  -- entries cannot be cancelled, which multiplied the retry rate in big towns (#22). A nil seq is an entry
  -- written before the counter existed, so it is let through.
  if d.seq ~= nil and st.retry_seq ~= nil and st.retry_seq ~= d.seq then return end
  local colony = storage.colonies[st.colony_id]
  if colony then M.assign(colony, d.un) end
end)

-- Crops ripen on a scheduled event per planted plot (no per-tick scanning).
scheduler.register("farm.ripen", function(d)
  local colony = storage.colonies[d.colony_id]
  local plot = colony and colony.plots and colony.plots[d.un]
  if not (plot and plot.entity.valid) then return end
  if plot.stage ~= farm.GROWING then return end
  plot.stage, plot.ripe_at = farm.RIPE, nil
  plot.entity.graphics_variation = farm.RIPE
  for _, h in pairs(colony.huts or {}) do
    if h.job == "farm" and h.entity.valid then
      colony.no_site[h.entity.unit_number] = nil
    end
  end
  -- A whole field ripens in one tick, and each reassignment walks the town; once per tick is plenty, since
  -- idle colonists also re-check on their own `work.retry` timer.
  if colony.reassign_tick ~= game.tick then
    colony.reassign_tick = game.tick
    colony_mod.reassign_workforce(colony)
  end
end)

scheduler.register("work.finish", function(d)
  local st = storage.unit_state[d.un]
  if not (st and st.state == "working") then return end
  local colony = storage.colonies[st.colony_id]
  local e = colony and colony.colonists[d.un]
  if not (e and e.valid and colony.hall.valid) then return end
  local hut, site = st.hut, st.site
  if st.job == "forest" then
    -- Replanting (#97): a position trip, so there is no site entity to validate - plant() re-checks the hole.
    if not (hut and hut.entity.valid) then
      if hut and hut.workers then hut.workers[d.un] = nil end
      M.release(st)
      M.assign(colony, d.un)
      return
    end
    -- One planted tree = one spade use; a walk that ends on a paved-over hole wears nothing.
    if plant(colony, hut, st) then use_tool(hut) end
    -- Nothing to carry home: back to the hut, where the keep-post fast path claims the next hole. The forester
    -- walks out to every tree it plants, the same way a harvester walks out to every tree it fells.
    st.site, st.site_key, st.carry = nil, nil, nil
    st.state = "to_hut"
    go(e, hut.entity.position, 3)
    return
  end
  if not (hut and hut.entity.valid and site and site.valid) then
    -- tree cut by the player, ore exhausted or hut removed while we were working: no yield, retry
    if hut and hut.workers then hut.workers[d.un] = nil end
    M.release(st)
    M.assign(colony, d.un)
    return
  end
  use_tool(hut)   -- one completed trip = one use of the hut's tool
  local pos, k, item, n = site.position, key(site), site.name, 0
  local spore_surface = e.surface   -- capture before the site is destroyed; the colonist is still on its own surface
  if st.job == "chop" then
    colony.claimed[k] = nil; site.destroy()
    item, n = M.YIELD.chop.item, M.YIELD.chop.count + (colony_mod.spec_of and colony_mod.spec_of(colony) == "forest" and 1 or 0)
  elseif st.job == "forage" then
    colony.claimed[k] = nil; site.destroy()
    item, n = M.YIELD.forage.item, M.YIELD.forage.count
    colony_mod.on_forage_harvested(colony, pos)     -- the patch grows back in place, later
  elseif st.job == "farm" then
    colony.claimed[k] = nil
    local plot = colony.plots and colony.plots[site.unit_number]
    if plot and plot.entity.valid then
      if plot.stage == farm.RIPE then
        n = farm.harvest_yield(farm.fertility(site.surface.get_tile(site.position).name), plot.fertilized,
          colony_mod.spec_of and colony_mod.spec_of(colony) == "fertile" and 1 or 0)
        item = "colony-produce"
        plot.stage, plot.ripe_at, plot.fertilized = farm.FALLOW, nil, nil
        site.graphics_variation = farm.FALLOW
      elseif plot.stage == farm.FALLOW then
        plot.stage, plot.ripe_at = farm.GROWING, game.tick + farm.GROW_TICKS
        site.graphics_variation = farm.GROWING
        -- Only fertilize when the fertilizer is actually taken: a hauler (or the player) can empty the hut between
        -- the plot being chosen and planting finishing, and a doubled harvest must be paid for.
        if hut and hut.entity and hut.entity.valid
            and hut.entity.remove_item{name = "colony-fertilizer", count = 1} >= 1 then
          plot.fertilized = true
        end
        scheduler.after(farm.GROW_TICKS, "farm.ripen", {colony_id = colony.id, un = site.unit_number})
      end
    end
  elseif st.job == "preserve" then
    -- Curing or cooking happens here, in the hut, out of the hut's own inventory: the input offer keeps it stocked.
    -- The output is carried home like any other hut yield, so the processed food rides existing hauling.
    if hut.entity.name == toolsmith.NAME then
      -- A tool is made from the wood, iron and copper in the Toolsmith's own chest, then carried home like any yield.
      local tool, recipe = toolsmith_pick(colony, hut)
      if tool then
        for ingredient, count in pairs(recipe) do hut.entity.remove_item{name = ingredient, count = count} end
        for ingredient, count in pairs(recipe) do stats.consumed(colony, ingredient, count) end
        item, n = tool, 1
        M.tools_made = M.tools_made + 1
        rendering.draw_text{text = {"colony-message.workshop-made", "[item=" .. tool .. "]"}, surface = hut.entity.surface,
          target = {entity = hut.entity, offset = {0, -2.5}}, color = {0.8, 1, 0.8}, scale = 1, alignment = "center",
          time_to_live = 120}
      end
    elseif hut.entity.name == "colony-kitchen" then
      local recipe = kitchen.recipe(chest_contents(hut.entity) or {})
      if recipe then
        hut.entity.remove_item{name = kitchen.PRODUCE, count = kitchen.PRODUCE_PER_BATCH}
        hut.entity.remove_item{name = kitchen.WATER, count = kitchen.WATER_PER_BATCH}
        stats.consumed(colony, kitchen.PRODUCE, kitchen.PRODUCE_PER_BATCH)
        stats.consumed(colony, kitchen.WATER, kitchen.WATER_PER_BATCH)
        item, n = recipe.product, kitchen.PRODUCT_PER_BATCH
      end
    elseif hut.entity.name == "colony-cannery" then
      local recipe = cans.recipe(chest_contents(hut.entity) or {})
      if recipe then
        hut.entity.remove_item{name = "iron-plate", count = cans.PLATES_PER_BATCH}
        hut.entity.remove_item{name = "colony-water", count = cans.WATER_PER_BATCH}
        hut.entity.remove_item{name = recipe.raw, count = 1}
        stats.consumed(colony, "iron-plate", cans.PLATES_PER_BATCH)
        stats.consumed(colony, "colony-water", cans.WATER_PER_BATCH)
        stats.consumed(colony, recipe.raw, 1)
        item, n = recipe.product, cans.PRODUCT_PER_BATCH
        M.cans_made = M.cans_made + 1
      end
    else
      -- Re-check readiness at completion: fruit can spoil during the walk, and the tech can only go from
      -- unresearched to researched, but a stale in-flight trip must never turn over-ripe fruit into fresh jam.
      local recipe = preserve.recipe(preserve_inputs(hut))
      if recipe then
        -- Meat/fish leave `count` nil (use the legacy batch of one); Gleba fruit (#70) carries 2 fruit / 1 pulp.
        local raw_count = recipe.count or preserve.RAW_PER_BATCH
        hut.entity.remove_item{name = preserve.SALT, count = preserve.SALT_PER_BATCH}
        hut.entity.remove_item{name = recipe.raw, count = raw_count}
        stats.consumed(colony, preserve.SALT, preserve.SALT_PER_BATCH)
        stats.consumed(colony, recipe.raw, raw_count)
        item, n = recipe.product, preserve.PRODUCT_PER_BATCH
        -- A raw Gleba fruit arrived from a harvest that kicked up spores (#70 review: Gleba has no vanilla
        -- trees or Nauvis forage patches, so chop/forage alone never fired on that surface). Model that
        -- upstream burst when the fruit enters the colony's food chain, and only on a real spore surface.
        -- Two args: pollute's 3rd argument is an entity prototype for statistics, not a pollutant type.
        if gleba.is_raw(recipe.raw) and planet.is_spore(hut.entity.surface) then
          hut.entity.surface.pollute(hut.entity.position, gleba.SPORE_PER_HARVEST)
        end
      end
    end
  elseif st.job == "fish" then
    item, n = "colony-fish", fishing.FISH_PER_TRIP + (colony_mod.spec_of and colony_mod.spec_of(colony) == "coast" and 1 or 0)
  elseif st.job == "mine" and site.type == "simple-entity" then
    -- A rock: take its whole yield of the targeted ore (or best-ranked ore) that the colony still wants, and it is gone.
    if st.ore and rock_yield(site, st.ore) > 0 and (st.overflow or not colony_mod.quota_met(colony, st.ore)) then
      item, n = st.ore, rock_yield(site, st.ore)
    else
      for _, ore in ipairs(mine_plan.order(hut.ores)) do
        local y = rock_yield(site, ore)
        if y > 0 and (st.overflow or not colony_mod.quota_met(colony, ore)) then item, n = ore, y; break end
      end
    end
    if n > 0 then
      site.destroy()
      -- Mining on a spore surface emits spores, not the normal pollution this constant models (#70 review).
      -- Gleba has no mining spore rule, so do not silently invent one here.
      if not planet.is_spore(e.surface) then e.surface.pollute(pos, M.MINE_POLLUTION) end
    end
  elseif st.job == "mine" then
    n = math.min(M.MINE_PER_TRIP + (colony_mod.spec_of and colony_mod.spec_of(colony) == "industrial" and 1 or 0), site.amount or 0)
    if n > 0 then
      if site.amount > n then
        site.amount = site.amount - n
      elseif site.deplete then
        site.deplete()
      else
        site.destroy()
      end   -- 0 is not a legal amount (#10, #54)
      -- As above: no unmodelled spore burst from mining on Gleba (1:1 depletion, zero electricity, but not
      -- zero pollution on an ordinary surface).
      if not planet.is_spore(e.surface) then
        e.surface.pollute(pos, M.MINE_POLLUTION)
      end
    end
  elseif st.job == "heal" then
    -- Doctors (#47) stay on duty while there is medicine and someone to treat; the cures themselves happen in
    -- the colony evaluation (scripts/illness.lua), which counts the doctors working here.
    local lock = colony.locks and colony.locks[d.un]
    if not M.is_sleep_time(e.surface) and (colony.sick_count or 0) > 0 and hut.entity.get_item_count(illness.MEDICINE) > 0 and (not lock or lock == "heal") then
      e.commandable.set_command{type = defines.command.stop, ticks_to_wait = 4294967295, distraction = defines.distraction.none}
      scheduler.after(M.WORK_TICKS + (d.un * 23) % 240, "work.finish", {un = d.un})
      return
    end
    if hut.workers then hut.workers[d.un] = nil end
    M.release(st)
    M.assign(colony, d.un)
    return
  elseif st.job == "research" then
    -- Lab research is performed natively by the engine while powered and stocked (#42).
    -- Scholars maintain and staff the facility.
    local contents = chest_contents(hut.entity)
    local packs = science.PACKS_BY_LAB[hut.entity.name] or {}
    local have = false
    if contents then
      for _, p in ipairs(packs) do
        if (contents[p] or 0) > 0 then have = true; break end
      end
    end
    local lock = colony.locks and colony.locks[d.un]
    if not M.is_sleep_time(e.surface) and have and (not lock or lock == "research") then
      if e and e.valid and hut.entity.valid then
        e.commandable.set_command{type = defines.command.stop, ticks_to_wait = 4294967295, distraction = defines.distraction.none}
        work_ring(e, hut.entity.position)
      end
      scheduler.after(M.WORK_TICKS + (d.un * 23) % 240, "work.finish", {un = d.un})
      return
    else
      if hut.workers then hut.workers[d.un] = nil end
      local def = labour.HUTS[hut.entity.name]
      update_lab_status(hut.entity, worker_count(hut), def and def.capacity or 2)
      M.release(st)
      M.assign(colony, d.un)
      return
    end
  end
  if n <= 0 then
    if hut.workers then hut.workers[d.un] = nil end
    M.release(st)
    M.assign(colony, d.un)
    return
  end
  -- A real Gleba harvest kicks up spores (#70). Only chop/forage emit, and ONLY on a spore surface: the guard
  -- keeps a Nauvis harvest from gaining ordinary pollution from a Gleba rule. Two args: pollute's 3rd argument
  -- is an entity prototype for statistics, not a pollutant type.
  if gleba.emits_spores(st.job) and planet.is_spore(spore_surface) then
    spore_surface.pollute(pos, gleba.SPORE_PER_HARVEST)
  end
  popup(e.surface, pos, {"", "+" .. n .. " ", item_name(item)})
  stats.produced(colony, item, n)
  -- Yield goes into the hut that employed the colonist: the hut is the forward stockpile, and a hauler
  -- carries it inward (hut_collect_offer) instead of every worker walking each load to the Town Hall.
  st.carry = {{item = item, count = n}}
  colony.ledger_cache = nil
  st.state = "to_hut"
  go(e, hut.entity.position, 3)
end)

scheduler.register("construct.finish", function(d)
  local st = storage.unit_state[d.un]
  -- #58 re-review: the job alone is not enough. A whistle lease preserves `job = "construct"` but replaces
  -- the state with "commanded", so a 30-tick timer scheduled before the order must not revive a build the
  -- colonist never reached - otherwise it writes `state = "idle"` and reassigns, cancelling a live order.
  -- Only the two states that actually arm this timer may finish it; any other state (commanded, idle,
  -- sleeping, sheltered, a new trip) makes the stale timer a no-op.
  if not (st and (st.state == "building" or st.state == "repairing")) then return end
  local colony = storage.colonies[st.colony_id]
  local e = colony and colony.colonists[d.un]
  if not (colony and e and e.valid) then return end
  if st.site_key then colony.claimed[st.site_key] = nil end
  local site = st.site
  if st.kind == "build" then
    -- `revive` consumes the ghost, so capture what we need for the message first.
    local is_ghost = site and site.valid and site.type == "entity-ghost"
    local pos = is_ghost and {x = site.position.x, y = site.position.y}
    local ghost_name = is_ghost and site.ghost_name
    local ghost_tags = is_ghost and site.tags
    local built = nil
    if is_ghost then
      local _, new_ent = site.revive{raise_revive = true}
      built = new_ent
      if not built and site.valid then
        -- Initial revive failed: clear trees and rocks on the ghost footprint
        local box = site.bounding_box
        for _, blocker in ipairs(site.surface.find_entities_filtered{area = box, type = {"tree", "simple-entity"}}) do
          if blocker.valid then blocker.destroy() end
        end
        -- Only nudge units that are actually inside the ghost footprint (excluding the builder itself)
        for _, blocker_unit in ipairs(site.surface.find_entities_filtered{area = box, type = {"unit", "character", "car", "spider-vehicle"}}) do
          if blocker_unit.valid and blocker_unit.unit_number ~= d.un then
            local aside = aside_from(site, blocker_unit.position)
            local safe = site.surface.find_non_colliding_position(blocker_unit.name, aside, 4, 0.2) or aside
            blocker_unit.teleport(safe)
          end
        end
        local _, retry_ent = site.revive{raise_revive = true}
        built = retry_ent
      end
    end
    if built then
      if ghost_tags then colony_mod.apply_tags(colony, built, ghost_tags) end
      for _, s in ipairs(st.carry or {}) do stats.consumed(colony, s.item, s.count) end
      st.carry = nil                            -- the ghost consumed the materials
      if colony.ghosts then colony.ghosts[st.site_key] = nil end
      popup(e.surface, pos or e.position, {"", "Built ", item_name(ghost_name)})
    else
      local attempts = st.attempts or 0
      local blocker = site and site.valid and unit_blocking(site, d.un)
      if attempts < 3 and (blocker or (site and site.valid)) then
        st.attempts = attempts + 1
        colony.claimed[st.site_key] = true       -- the site is still ours, just not reachable yet
        st.state = "to_construct"                -- arriving again re-arms the work timer and retries
        local aside = aside_from(site, e.position)
        local safe = site.surface.find_non_colliding_position("colony-colonist", aside, 3, 0.5) or aside
        go(e, safe, 1)
        return
      end
      if st.carry then return_to_hall(colony, st.carry) end
      st.carry = nil
      colony.ghost_blocked = colony.ghost_blocked or {}
      colony.ghost_blocked[st.site_key] = game.tick + 180   -- blocked site: retry in 3 seconds, not 60!
    end
  else
    local packs = 0
    for _, s in ipairs(st.carry or {}) do if s.item == construct.REPAIR_PACK then packs = packs + s.count end end
    st.carry = nil
    if site and site.valid and packs > 0 then
      local health, used = construct.repaired(site.health, site.max_health)
      site.health = health
      if used then
        packs = packs - 1
        stats.consumed(colony, construct.REPAIR_PACK, 1)
        popup(e.surface, site.position, {"", "Repaired ", item_name(site.name)})
      end
    end
    if packs > 0 then return_to_hall(colony, {{item = construct.REPAIR_PACK, count = packs}}) end
  end
  st.state = "idle"
  st.site = nil
  st.kind = nil
  -- A trip finishing is routine, not a structural change: wake a rotating batch (M.WAKE_LIMIT), not the town,
  -- or every harvest completion re-runs the job matrix for every idle colonist (#22).
  wake_idle_colonists(colony, d.un, M.WAKE_LIMIT)
  M.assign(colony, d.un)
end)

function M.wake_up(colony, un, e)
  local st = storage.unit_state and storage.unit_state[un]
  if not (st and (st.state == "sleeping" or st.state == "to_bed")) then return end
  e = e or (colony and colony.colonists and colony.colonists[un])
  if not (colony and e and e.valid) then return end
  local house = st.house or (colony and colony_mod.house_of_colonist(colony, un))
  e.destructible = true
  if house and house.valid then
    local out_pos = door_point(e.surface, house) or house.position
    e.teleport(out_pos)
    popup(e.surface, out_pos, "☀️")
  else
    popup(e.surface, e.position, "☀️")
  end
  clear_label(un)
  clear_carry_sprite(un)
  st.house = nil
  st.state = "idle"
  M.assign(colony, un)
end

scheduler.register("work.sleep_check", function(d)
  local st = storage.unit_state and storage.unit_state[d.un]
  if not (st and (st.state == "sleeping" or st.state == "to_bed")) then return end
  local colony = storage.colonies[st.colony_id]
  local e = colony and colony.colonists and colony.colonists[d.un]
  if not (colony and e and e.valid) then return end
  local house = st.house
  if not (house and house.valid) then house = colony_mod.house_of_colonist(colony, d.un) end
  if M.is_sleep_time(e.surface) then
    if house and house.valid then
      st.house = house
      st.state = "sleeping"
      e.teleport(house.position)
      e.destructible = false
      popup(house.surface, house.position, "💤")
      e.commandable.set_command{type = defines.command.stop, ticks_to_wait = 4294967295, distraction = defines.distraction.none}
      clear_label(d.un)
      clear_carry_sprite(d.un)
      scheduler.after(180 + (d.un * 13) % 120, "work.sleep_check", d)
    else
      e.destructible = true
      clear_label(d.un)
      clear_carry_sprite(d.un)
      st.house = nil
      st.state = "idle"
      M.assign(colony, d.un)
    end
  else
    M.wake_up(colony, d.un, e)
  end
end)

events.on(defines.events.on_ai_command_completed, function(ev)
  local st = storage.unit_state[ev.unit_number]
  if not st then return end
  -- #58/#57: scripts/command.lua and scripts/patrol.lua own their leases' completion. A patrol's
  -- attack_area + by_enemy does not emit a completion while a target lives, and when one does fire it is
  -- only an early-release hint for the patrol adapter - work.lua must never reassign a patrolling unit.
  if st.state == "commanded" or st.state == "patrolling" or st.state == "patrol-engage" then return end
  if st.state == "eva-repair" then return end   -- #69: the EVA finish timer owns this lease
  local colony = storage.colonies[st.colony_id]
  if not colony then return end
  if st.state == "to_platform" then
    local e = unit_entity(colony, ev.unit_number)
    if ev.result == defines.behavior_result.success and e and e.valid then
      st.state = "waiting_train"
      set_label(e, "waiting for a train 🚉")
    else
      storage.unit_state[ev.unit_number] = {colony_id = colony.id, state = "idle"}   -- cannot reach it: stay
      M.assign(colony, ev.unit_number)
    end
    return
  end
  if st.state == "to_shelter" then
    -- Inside: out of reach of the enemy until the all-clear. A shelter it cannot reach leaves it exposed, and
    -- the next alarm check sends it to another one.
    local e = unit_entity(colony, ev.unit_number)
    if not (e and e.valid) then return end
    if ev.result == defines.behavior_result.success and st.shelter and st.shelter.valid then
      st.state = "sheltered"
      e.destructible = false
      e.commandable.set_command{type = defines.command.stop, ticks_to_wait = 4294967295, distraction = defines.distraction.none}
      set_label(e, "sheltering 🛡")
    else
      st.state, st.shelter = "exposed", nil
    end
    return
  end
  -- A truck heading home parks wherever it gave up, rather than looping on an unreachable pool.
  if st.state == "to_park" then truck_home(colony, ev.unit_number); return end
  -- A guard whose attack command failed is the fight branch's business (below): it retries up to
  -- garrison.MAX_ATTEMPTS before standing down. Every other failed command is a dead end that releases the trip.
  local guard_fight = st.job == "guard" and st.state == "guarding-fight"
  local militia_fight = st.job == "militia" and st.state == "militia-fight"  -- M3: the strike timer owns it
  if ev.result ~= defines.behavior_result.success and st.job ~= "hunt" and st.state ~= "to_bed"
      and not guard_fight and not militia_fight then
    if st.state == "to_construct" and (st.path_attempts or 0) < 3 then
      st.path_attempts = (st.path_attempts or 0) + 1
      local e = unit_entity(colony, ev.unit_number)
      if e and e.valid and st.site and st.site.valid then
        local dest_rad = (st.kind == "build" and st.site.valid) and site_radius(st.site) or 1
        local dest_target = st.site.position
        if dest_target and dist2(e.position, dest_target) <= (dest_rad + 1.5) * (dest_rad + 1.5) then
          st.state = st.kind == "build" and "building" or "repairing"
          e.commandable.set_command{type = defines.command.stop, ticks_to_wait = 4294967295, distraction = defines.distraction.none}
          work_ring(e, st.site.position)
          scheduler.after(construct.WORK_TICKS, "construct.finish", {un = ev.unit_number})
          return
        elseif dest_target then
          go(e, dest_target, dest_rad + 0.5)
          return
        end
      end
    end
    M.release(st)
    M.assign(colony, ev.unit_number)
    return
  end
  if st.state == "to_pickup" then
    local e = unit_entity(colony, ev.unit_number)
    st.state, st.next_state, st.pickup = st.next_state, nil, nil
    if e and e.valid then go(e, st.dest, 3) end
    return
  end
  if st.state == "to_pool" then
    local e = unit_entity(colony, ev.unit_number)
    if not (e and e.valid and st.pool.entity.valid and board(colony, ev.unit_number, e, st)) then
      M.release(st)                                -- car back to the pool (or hall), the claimed load to the hall
      M.assign(colony, ev.unit_number)
    end
    return
  end
  if st.state == "to_tower" then
    local e2 = unit_entity(colony, ev.unit_number)
    local surf = (e2 and e2.valid and e2.surface)
      or (st.hut and st.hut.entity and st.hut.entity.valid and st.hut.entity.surface)
    if surf and M.is_sleep_time(surf) then
      st.state = "idle"
      M.assign(colony, ev.unit_number)
      return
    end
    -- Posted: hold at the door with a stop order; the scan decides who to engage.
    st.state = "guarding"
    if e2 and e2.valid then
      e2.commandable.set_command{type = defines.command.stop, ticks_to_wait = 4294967295, distraction = defines.distraction.none}
      set_label(e2, M.LABELS.guard, true)
    end
    scheduler.after(garrison.CHECK_TICKS + (ev.unit_number * 29) % 120, "garrison.scan", {un = ev.unit_number})
    return
  end
  if st.job == "guard" and st.state == "guarding-fight" then
    local e2 = unit_entity(colony, ev.unit_number)
    local surf = (e2 and e2.valid and e2.surface)
      or (st.hut and st.hut.entity and st.hut.entity.valid and st.hut.entity.surface)
    local night = surf and M.is_sleep_time(surf)
    if not night and ev.result ~= defines.behavior_result.success and st.site and st.site.valid
        and st.hut and st.hut.entity and st.hut.entity.valid
        and dist2(st.site.position, st.hut.entity.position) <= (garrison.RANGE + 4) ^ 2
        and (st.attempts or 1) < garrison.MAX_ATTEMPTS then
      st.attempts = (st.attempts or 0) + 1
      if e2 and e2.valid then M.command_attack(e2, st.site); return end
    end
    -- One engagement just finished (kill or done trying): weapon wear or ammo pays once per engagement.
    use_weapon(st.hut)
    st.site, st.engaged, st.attempts = nil, nil, nil
    if night then
      st.state = "idle"
      M.assign(colony, ev.unit_number)
      return
    end
    local dp = e2 and e2.valid and st.hut and st.hut.entity and st.hut.entity.valid
      and (door_point(e2.surface, st.hut.entity) or st.hut.entity.position)
    if e2 and e2.valid and dp and dist2(e2.position, dp) > 3 * 3 then
      st.state = "to_tower"
      go(e2, dp, 0.5)
      return
    end
    st.state = "guarding"
    if e2 and e2.valid then
      e2.commandable.set_command{type = defines.command.stop, ticks_to_wait = 4294967295, distraction = defines.distraction.none}
    end
    scheduler.after(garrison.CHECK_TICKS + (ev.unit_number * 29) % 120, "garrison.scan", {un = ev.unit_number})
    return
  end
  if st.state == "to_bed" then
    local e = unit_entity(colony, ev.unit_number)
    local house = st.house or (colony and colony_mod.house_of_colonist(colony, ev.unit_number))
    if e and e.valid and house and house.valid then
      st.state = "sleeping"
      e.teleport(house.position)
      e.destructible = false
      e.commandable.set_command{type = defines.command.stop, ticks_to_wait = 4294967295, distraction = defines.distraction.none}
      clear_label(ev.unit_number)
      clear_carry_sprite(ev.unit_number)
      popup(house.surface, house.position, "💤")
      scheduler.after(180 + (ev.unit_number * 13) % 120, "work.sleep_check", {un = ev.unit_number})
    elseif e and e.valid then
      e.destructible = true
      clear_label(ev.unit_number)
      clear_carry_sprite(ev.unit_number)
      st.state = "idle"
      st.house = nil
      M.assign(colony, ev.unit_number)
    end
    return
  end
  if st.state == "hunting" then
    -- The engine reports the attack command finished when the animal dies - or when it cannot be reached.
    local animal = st.site
    if st.site_key then colony.claimed[st.site_key] = nil; st.site_key = nil end
    if animal and animal.valid and (st.attempts or 0) < hunting.MAX_ATTEMPTS then
      st.attempts = (st.attempts or 0) + 1
      st.site_key = "boar:" .. animal.unit_number
      colony.claimed[st.site_key] = true
      M.command_attack(unit_entity(colony, ev.unit_number), animal)
      return
    end
    st.site = nil
    local e = unit_entity(colony, ev.unit_number)
    if st.carry and st.hut and st.hut.entity.valid and e and e.valid then
      use_weapon(st.hut)                          -- a kill is a completed trip: weapon wear or ammo pays
      st.state = "to_hut"
      go(e, st.hut.entity.position, 3)
      return
    end
    if st.hut and st.hut.workers then st.hut.workers[ev.unit_number] = nil end
    M.assign(colony, ev.unit_number)
    return
  end
  if st.state == "to_construct" then
    st.state = st.kind == "build" and "building" or "repairing"
    local e = unit_entity(colony, ev.unit_number)
    if e and e.valid then
      e.commandable.set_command{type = defines.command.stop, ticks_to_wait = 4294967295, distraction = defines.distraction.none}
      if st.site and st.site.valid then work_ring(e, st.site.position) end
    end
    scheduler.after(construct.WORK_TICKS, "construct.finish", {un = ev.unit_number})
    return
  end
  if st.state == "to_house" then
    local target = st.target
    if target and target.entity.valid and st.carry then
      local inserted, refused = 0, {}
      for _, s in ipairs(st.carry) do
        local n = target.entity.insert{name = s.item, count = s.count}
        inserted = inserted + n
        if n < s.count then refused[#refused + 1] = {item = s.item, count = s.count - n} end
      end
      -- The house's cached stock (colony.house_stock_cached) predates this drop. Expire it so the next haul
      -- plan sees the delivery instead of sending another hauler to top up a house that is already full.
      target.stock_tick = nil
      target.tool_cache, target.tool_tick = nil, nil
      if st.inflight_target and st.inflight_target.inflight then
        st.inflight_target.tool_cache, st.inflight_target.tool_tick = nil, nil
        for _, s in ipairs(st.carry) do
          st.inflight_target.inflight[s.item] = math.max((st.inflight_target.inflight[s.item] or 0) - s.count, 0)
        end
        -- A machine just got items: its cached need list is stale, so drop it until the next sweep re-reads
        -- the inventory. Without this the colony would re-request the same load every trip.
        if st.inflight_target.requests then
          st.inflight_target.need, colony.machine_dirty = nil, true
        end
      end
      if #refused > 0 then return_to_hall(colony, refused) end
      if inserted == 0 then target.blocked_until = game.tick + 600 end   -- machine refuses these items: stop retrying for a while
      st.carry = nil
      -- Spoilage (#78): a house that fills up with garbage cannot take food, and this colonist is already
      -- standing here, so clearing it costs a trip nobody had to plan.
      local e = unit_entity(colony, ev.unit_number)
      local bin = e and e.valid and colony_mod.nearest_bin(colony, target.entity.position)
      local spoil = bin and target.entity.remove_item{name = compost.SOURCE, count = M.CARRY_CAP}
      if spoil and spoil > 0 then
        st.carry, st.state, st.bin = {{item = compost.SOURCE, count = spoil}}, "to_bin", bin
        go(e, bin.entity.position, 3)
        return
      end
    else M.release(st) end
    if st.trailer then return_trailer(colony, st, unit_entity(colony, ev.unit_number)) end
    st.state = "idle"
    wake_idle_colonists(colony, ev.unit_number, M.WAKE_LIMIT)
    M.assign(colony, ev.unit_number)
  elseif st.state == "to_bin" then
    local e = unit_entity(colony, ev.unit_number)
    local bin, carry = st.bin, st.carry
    st.bin, st.carry = nil, nil
    local leftover, dropped = {}, 0
    if bin and bin.entity.valid then
      for _, s in ipairs(carry or {}) do
        local n = bin.entity.insert{name = s.item, count = s.count}
        dropped = dropped + n
        if n < s.count then leftover[#leftover + 1] = {item = s.item, count = s.count - n} end
      end
    else leftover = carry or {} end
    -- A bin full or gone is not a reason to lose the load; the hall is a poor home for spoilage but the bin
    -- can be rebuilt, and the next delivery clears it out again.
    if #leftover > 0 then return_to_hall(colony, leftover) end
    if dropped > 0 and e and e.valid then popup(e.surface, e.position, {"", "Composted ", tostring(dropped)}) end
    if st.trailer then return_trailer(colony, st, e) end
    st.state = "idle"
    wake_idle_colonists(colony, ev.unit_number, M.WAKE_LIMIT)
    M.assign(colony, ev.unit_number)
  elseif st.state == "to_site" then
    st.state = "working"
    local e = unit_entity(colony, ev.unit_number)
    if e and e.valid then
      e.commandable.set_command{type = defines.command.stop, ticks_to_wait = 4294967295, distraction = defines.distraction.none}
      if st.site and st.site.valid then
        work_ring(e, st.site.position, site_radius(st.site) * 0.75)
      elseif st.site and st.site.x then
        -- A planting hole (#97) is a position, not an entity: ring the spot itself, at the sapling's size.
        work_ring(e, st.site, 0.75)
      end
    end
    if st.hut and st.hut.job == "research" and st.hut.entity.valid then
      local def = labour.HUTS[st.hut.entity.name]
      update_lab_status(st.hut.entity, worker_count(st.hut), def and def.capacity or 2)
    end
    -- Inspired colonists (a Tavern at 1.25 or a Theatre at 1.5, #48) finish each job sooner. The shared
    -- quality-based rule keeps work and research in step; a Tavern still gives the old 480 -> 384 ticks.
    -- Steel tools (#95): a steel axe/pickaxe/hoe works its spell 20% faster (480 -> 384 ticks).
    local base = M.WORK_TICKS
    if st.hut and st.hut.entity.valid and st.hut.entity.name == toolsmith.NAME then base = toolsmith.work_ticks(base)
    elseif st.hut and st.hut.entity.valid and (st.hut.job == "chop" or st.hut.job == "mine" or st.hut.job == "farm") then
      local def = labour.HUTS[st.hut.entity.name]
      if def and def.tools then
        local best = labour.best_tool(chest_contents(st.hut.entity) or {}, def.tools)
        base = labour.work_ticks(base, best)
      end
    end
    local ticks = inspiration.work_ticks(base, colony_mod.inspiration_quality(colony, ev.unit_number))
    ticks = illness.work_ticks(ticks, colony_mod.is_sick(ev.unit_number))   -- the sick work at half speed (#47)
    -- Panacea serum (#69): issued from colony stock, halves every work spell on top of the other buffs.
    ticks = gear.work_ticks(ticks, gear.present(colony_mod.stock_table(colony), gear.ITEM.panacea))
    -- Off-world work (#69): hostile worlds need an Enviro-Suit, platforms need an EVA Airlock and a jetpack.
    -- The two penalties never stack - a platform uses the EVA rule instead of the hostile-world one.
    local hall = colony and colony.hall
    local surface = hall and hall.valid and hall.surface
    local stock = colony_mod.stock_table(colony)
    if surface and planet.is_platform(surface) then
      local ready = #colony_mod.airlock_list(colony) > 0 and gear.present(stock, eva.JETPACK)
      ticks = eva.work_ticks(ticks, true, ready)
    else
      ticks = enviro.work_ticks(ticks, surface ~= nil and planet.is_exotic(surface),
        gear.present(stock, enviro.SUIT))
    end
    scheduler.after(ticks + (ev.unit_number * 23) % 240, "work.finish", {un = ev.unit_number})
  elseif st.state == "to_hut" then
    local e = unit_entity(colony, ev.unit_number)
    local hut_entity = st.hut and st.hut.entity
    local refused = {}
    if st.hut then st.hut.tool_cache, st.hut.tool_tick = nil, nil end   -- new tools may have arrived (#54)
    if hut_entity and hut_entity.valid then
      colony.no_site[hut_entity.unit_number] = nil
      if st.carry then
        for _, s in ipairs(st.carry) do
          local n = hut_entity.insert{name = s.item, count = s.count}
          if n < s.count then refused[#refused + 1] = {item = s.item, count = s.count - n} end
        end
      end
    else
      refused = st.carry or {}
    end
    st.carry = nil
    colony.ledger_cache = nil
    if #refused > 0 then
      if e and e.valid and colony.hall.valid then
        st.carry, st.state = refused, "to_hall"     -- hut full or gone: fall back to the Town Hall
        go(e, colony.hall.position, 3)
        return
      end
      if e and e.valid then
        for _, s in ipairs(refused) do
          e.surface.spill_item_stack{position = e.position, stack = {name = s.item, count = s.count}, allow_belts = false}
        end
      end
    end
    st.state = "idle"
    wake_idle_colonists(colony, ev.unit_number, M.WAKE_LIMIT)
    M.assign(colony, ev.unit_number)
  elseif st.state == "to_hall" then
    if st.carry then
      local dest_e = st.dest_entity
      if dest_e and dest_e.valid then
        local leftover = {}
        for _, s in ipairs(st.carry) do
          local n = dest_e.insert{name = s.item, count = s.count}
          if n < s.count then leftover[#leftover + 1] = {item = s.item, count = s.count - n} end
        end
        if #leftover > 0 then return_to_hall(colony, leftover) end
      else
        return_to_hall(colony, st.carry)
      end
    end
    st.carry = nil
    -- Both snapshots (colony.stock_cache and the storage_list one, TTL 30) predate this drop when the load went
    -- straight into a storage entity, so the very next haul plan would read the pre-delivery town and haul it
    -- again - or, worse, offer stock that is already in a crate.
    colony.ledger_cache, colony.stock_cache, colony.storage_cache = nil, nil, nil
    if st.trailer then return_trailer(colony, st, unit_entity(colony, ev.unit_number)) end
    st.state = "idle"
    wake_idle_colonists(colony, ev.unit_number, M.WAKE_LIMIT)
    M.assign(colony, ev.unit_number)
  end
end)

-- A hunter's kill is credited here, not in the work loop: the engine kills the animal, and `ev.cause` is the
-- only link between the dying animal and the hut the meat belongs in.
events.on(defines.events.on_entity_died, function(ev)
  if ev.entity.name ~= wildlife.ANIMAL then return end
  local cause = ev.cause
  local un = cause and cause.valid and cause.unit_number
  local st = un and storage.unit_state[un]
  if not (st and st.job == "hunt") then return end
  local n = hunting.MEAT_PER_KILL
  st.carry = st.carry or {}
  st.carry[#st.carry + 1] = {item = "colony-meat", count = n}
  local colony = storage.colonies[st.colony_id]
  if colony then colony.ledger_cache = nil end
  if ev.entity.surface and ev.entity.position then
    popup(ev.entity.surface, ev.entity.position, {"", "+" .. n .. " ", item_name("colony-meat")})
  end
end)

events.on(defines.events.on_object_destroyed, function(ev)
  local un = ev.useful_id
  if un and storage.unit_state and storage.unit_state[un]
      and settings and settings.global and settings.global["colony-debug-log"] and settings.global["colony-debug-log"].value then
    local st = storage.unit_state[un]
    log(string.format("[colony-destroyed] tick=%d colonist %s destroyed (job=%s state=%s colony=%s)",
      game.tick, tostring(un), tostring(st.job), tostring(st.state), tostring(st.colony_id)))
  end
  local st = un and storage.unit_state[un]
  if st then
    if st.hut and st.hut.workers then st.hut.workers[un] = nil end
    M.release(st)
    storage.unit_state[un] = nil
  end
  if un and storage.sick then storage.sick[un] = nil end
  if un and storage.age then storage.age[un] = nil end
  -- A truck destroyed on the road (a parked one is already gone from storage.trucks): the car is lost, the
  -- driver climbs out at the pool.
  local t = un and storage.trucks and storage.trucks[un]
  if t then
    storage.trucks[un] = nil
    local colony = storage.colonies[t.colony_id]
    if colony and colony.hall.valid then
      colony.hall.force.print({"colony-message.truck-lost"})
      release_driver(colony, t, (t.pool.entity.valid and t.pool.entity.position) or colony.hall.position)
    end
  end
  if un and storage.unit_labels and storage.unit_labels[un] then
    local lbl = storage.unit_labels[un]
    local obj = type(lbl) == "table" and lbl.obj or lbl   -- labels are {mode, obj} since schema 28
    if obj and obj.valid then obj.destroy() end
    storage.unit_labels[un] = nil
  end
  local carried = un and storage.carry_sprites and storage.carry_sprites[un]
  if carried then
    if carried.obj.valid then carried.obj.destroy() end
    storage.carry_sprites[un] = nil
  end
end)

local in_damage_bonus = false
events.on(defines.events.on_entity_damaged, function(ev)
  if in_damage_bonus then return end
  local attacker = ev.cause
  if not (attacker and attacker.valid and attacker.name == "colony-colonist") then return end
  local st = storage.unit_state and storage.unit_state[attacker.unit_number]
  local hut = st and st.hut
  if hut and hut_weapon(hut) == "gun" then
    if ev.entity and ev.entity.valid and ev.entity.health > 0 then
      in_damage_bonus = true
      ev.entity.damage(15, attacker.force, "physical", attacker)
      in_damage_bonus = false
    end
  end
end)

return M
