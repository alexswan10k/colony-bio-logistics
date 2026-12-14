-- Colony feedback (adapter): say what is wrong where the player is already looking. Every few seconds each
-- house, hut and Town Hall gets a status line on its tooltip (custom_status), and anything that is costing
-- the colony - a house about to starve, a hut that cannot get its tool, nothing left to harvest, no food at
-- all - goes into the native alert bar, clickable to the building. Rules are in model/advice.lua; this file
-- only reads the world and writes statuses and alerts.
local scheduler = require("scripts.scheduler")
local advice = require("scripts.model.advice")
local housing = require("scripts.model.housing")
local jobs = require("scripts.model.jobs")
local motor = require("scripts.model.motor")
local trailer = require("scripts.model.trailer")
local salt = require("scripts.model.salt")
local well = require("scripts.model.well")
local recreation = require("scripts.model.recreation")
local plaza = require("scripts.model.plaza")
local mortality = require("scripts.model.mortality")
local illness = require("scripts.model.illness")
local tower_model = require("scripts.model.tower")
local transit = require("scripts.transit")
local work = require("scripts.work")
local M = {}

M.TICKS = 300            -- status / alert refresh per colony
M.REALERT_TICKS = 1800   -- an unchanged alert is re-posted this often, in case the alert bar dropped it

local colony_mod   -- injected by scripts.colony via M.bind
function M.bind(c) colony_mod = c end

local DIODE = {green = defines.entity_status_diode.green, amber = defines.entity_status_diode.yellow,
  red = defines.entity_status_diode.red}
local NEED_ICON = {food = "colony-forage", water = "colony-water", heat = "wood", electricity = "small-electric-pole",
  comfort = "colony-furniture"}

local function item(name) return {"?", {"item-name." .. name}, {"entity-name." .. name}, name} end
local function need(id) return {"colony-gui.need-" .. id} end

local function house_status(h, colony)
  if not (h and h.entity and h.entity.valid) then return nil end
  local tier = housing.TIERS[h.kind]
  if not tier then return nil end
  local sat = housing.available(tier, colony_mod.house_stock_cached(h), colony_mod.is_powered(h))
  -- A house fed from a water tower shelf never holds its own water; don't nag the player about it (#96).
  if sat.water == false and colony_mod.tower_list then
    local r2 = tower_model.RADIUS * tower_model.RADIUS
    local hp = h.entity.position
    local towers = colony_mod.tower_list(colony)
    if type(towers) ~= "table" then towers = {} end
    for _, t in ipairs(towers) do
      local te = t and t.entity
      if te and te.valid then
        local tp = te.position
        local d2 = (tp.x - hp.x) ^ 2 + (tp.y - hp.y) ^ 2
        if d2 <= r2 then
          local tinv = te.get_inventory(defines.inventory.crafter_output)
          if tinv and tinv.get_item_count("colony-water") > 0 then sat.water = true; break end
        end
      end
    end
  end
  local r = advice.house{occupants = h.occupants or 0, capacity = tier.capacity, sat = sat, needs = tier.needs,
    hungry = h.hungry, starve_after = colony_mod.STARVE_AFTER}
  if not r then return nil end
  if r.key == "house-starving" then
    local seconds = math.ceil(r.args[2] * colony_mod.interval() / 60)
    return r, {"colony-status." .. r.key, need(r.args[1]), seconds}, NEED_ICON[r.args[1]]
  elseif r.key == "house-lacking" then
    return r, {"colony-status." .. r.key, need(r.args[1])}
  end
  if r.key == "house-ok" and h.inspired then
    local pct = math.floor(((h.inspiration_quality or 1.25) - 1) * 100 + 0.5)
    return r, {"colony-status.house-ok-inspired", r.args[1], r.args[2], pct}
  end
  return r, {"colony-status." .. r.key, r.args[1], r.args[2]}
end

local function hut_status(colony, h, stock, haul_rank)
  local def, tools, allowed, workers = work.hut_info(h)
  if h.job == "heal" then     -- a Clinic (#47) answers to the sick, not to sites
    local r = advice.clinic{medicine = h.entity.get_item_count(illness.MEDICINE), sick = colony.sick_count or 0,
      doctors = workers}
    return r, {"colony-status." .. r.key, r.args[1], r.args[2], r.args[3]}, illness.MEDICINE
  end
  -- A supply-gated hut is not staffable without its inputs. Most have no tool at all (a Smokehouse or Kitchen),
  -- but a Forester's Hut (#97) is tooled *and* supply-gated: it plants with wood out of its own chest, so
  -- `requires` names what it is actually waiting for and its line reads "no inputs", not "working".
  local inputs_missing = work.hut_inputs_missing(colony, h)
  local sites
  if h.job ~= "preserve" and h.job ~= "fish" and h.job ~= "research" and h.job ~= "heal" and h.job ~= "guard"
      and h.job ~= "militia" then
    sites = work.site_count(h)
  end
  local stuck = (colony.no_site[h.entity.unit_number] or 0) > game.tick
  if inputs_missing then
    sites = nil                 -- missing inputs outranks a stale/current no-sites scan
  elseif stuck or (sites and sites == 0) then
    sites = 0
  end
  local met, quota_item = work.hut_quota_met(colony, h)
  local nothing = h.entity.name == "colony-toolsmith" and #work.toolsmith_wanted(colony) == 0
  local inflight, hall_stock, tool_need = work.hut_tool_availability(h, stock)
  local reason, arg = advice.hut{quota_item = met and quota_item or nil, nothing_to_do = nothing,
    needs_tool = def.tool ~= nil, tool = tool_need or def.tool, tools = tools, capacity = def.capacity,
    limit = h.limit, workers = workers, inflight = inflight,
    hall_stock = hall_stock, sites = sites, inputs_missing = inputs_missing, haul_rank = haul_rank}
  if h.job == "guard" and reason == "paused" then
    return nil   -- an unmanned tower is a standing decision, not a problem to keep reporting
  end
  if not reason then
    return {level = "green"}, {"colony-status.hut-working", workers, allowed}
  end
  if reason == "quota-met" then
    return {level = "green"}, {"colony-advice.hut-quota-met", item(arg)}
  elseif reason == "nothing-to-do" then
    return {level = "green"}, {"colony-advice.hut-nothing-to-do"}
  end
  if reason == "no-tool-in-hall" then
    local kind, ingredient, n = work.tool_gap(colony, arg)
    if kind == "making" then
      return {level = "amber"}, {"colony-advice.hut-tool-crafting", item(arg)}
    elseif kind == "short" then
      return {level = "red"}, {"colony-advice.hut-tool-ingredients", item(arg), n, item(ingredient)}, arg
    end
    return {level = "red"}, {"colony-advice.hut-no-tool-in-hall", item(arg)}, arg
  end
  local level = (reason == "no-sites" or reason == "haul-off") and "red" or "amber"
  return {level = level}, {"colony-advice.hut-" .. reason}, h.entity.name
end

local function hall_status(colony)
  local pop, capacity = colony_mod.live_colonists(colony), colony_mod.capacity(colony)
  -- Under attack (#61) outranks everything: the alert points the player at the town while colonists hide.
  if colony.alarms and #colony.alarms > 0 then
    local hiding = 0
    local unit_state = storage.unit_state or {}
    for un in pairs(colony.colonists or {}) do
      local st = unit_state[un]
      if st and (st.state == "sheltered" or st.state == "to_shelter") then hiding = hiding + 1 end
    end
    return {level = "red"}, {"colony-advice.under-attack", hiding}, "gun-turret"
  end
  local problem
  if (jobs.effective(colony.priority).haul or 1) == 0 then problem = {"colony-advice.haul-off"}
  elseif pop > 0 and colony_mod.total_food(colony) <= 0 then problem = {"colony-advice.no-food"} end
  if problem then return {level = "red"}, problem, "colony-forage" end
  local g = advice.growth{pop = pop, capacity = capacity, d = colony.d or 0, parts = colony.d_parts or {},
    accept = colony.accept_migrants}
  local args = {}
  if g.args[1] then args[1] = {"colony-advice.factor-" .. g.args[1]} end
  return g, {"colony-status." .. g.key, args[1]}
end

local function set_status(e, level, label)
  if not (e and e.valid) then return end
  e.custom_status = {diode = DIODE[level] or DIODE.amber, label = label}
end

-- Post new or changed alerts, re-post stale ones, clear the ones whose problem went away.
local function sync_alerts(colony, problems)
  if type(colony) ~= "table" then return end
  problems = problems or {}
  local old = colony.alerted or {}
  if next(problems) == nil and next(old) == nil then
    colony.alerted = old
    return
  end
  local players = {}
  local hall = colony and colony.hall
  if hall and hall.valid and hall.force and hall.force.valid then
    for _, p in pairs(hall.force.connected_players) do
      local settings = p and p.mod_settings
      local setting = settings and settings["colony-alerts"]
      if setting and setting.value then players[#players + 1] = p end
    end
  end
  if #players == 0 then
    colony.alerted = old
    return
  end
  local now = {}
  for un, pr in pairs(problems) do
    if pr.entity and pr.entity.valid then
      local prev = old[un]
      local sig = serpent.line(pr.message)
      if prev and prev.sig == sig and game.tick - prev.at < M.REALERT_TICKS then
        now[un] = prev
      else
        for _, p in ipairs(players) do
          if p and p.valid then
            pcall(function()
              p.remove_alert{entity = pr.entity, type = defines.alert_type.custom}
              p.add_custom_alert(pr.entity, pr.icon, pr.message, true)
            end)
          end
        end
        now[un] = {entity = pr.entity, sig = sig, at = game.tick}
      end
    end
  end
  for un, prev in pairs(old) do
    if not now[un] and prev and prev.entity and prev.entity.valid then
      for _, p in ipairs(players) do
        if p and p.valid then
          pcall(function() p.remove_alert{entity = prev.entity, type = defines.alert_type.custom} end)
        end
      end
    end
  end
  colony.alerted = now
end

function M.update(colony)
  if type(colony) ~= "table" or colony_mod == nil then return end
  local problems = {}
  local function list(v)
    if type(v) == "table" then return v end
    return {}
  end
  local function report(e, r, label, icon)
    if not (e and e.valid) then return end
    set_status(e, r.level, label)
    local un = e.unit_number
    if r.level == "red" and icon and un then
      local signal_type = prototypes.item[icon] and "item" or (prototypes.entity and prototypes.entity[icon] and "entity")
      if signal_type then
        problems[un] = {entity = e, icon = {type = signal_type, name = icon}, message = label}
      end
    end
  end
  for _, h in ipairs(list(colony_mod.house_list(colony))) do
    -- #63: a dome-founded colony's core IS a house and IS `colony.hall`. Its diode belongs to the hall
    -- status written below, so skip the house line here instead of having the hall overwrite it.
    if h.entity ~= colony.hall then
      local r, label, icon = house_status(h, colony)
      if r then report(h.entity, r, label, icon or h.entity.name) end
    end
  end
  local stock = colony_mod.stock_table(colony)
  if type(stock) ~= "table" then stock = {} end
  local haul_rank = jobs.effective(colony.priority).haul or 1
  for _, h in pairs(colony.huts) do
    if h and h.entity and h.entity.valid and h.job ~= "research" then   -- labs keep their own staffed/unstaffed status
      local r, label, icon = hut_status(colony, h, stock, haul_rank)
      if r then report(h.entity, r, label, icon) end   -- an unmanned tower has no status of its own (#56)
    end
  end
  for _, p in ipairs(list(colony_mod.pool_list(colony))) do
    local e = p.entity
    if e and e.valid then
      local contents = {}
      local inv = e.get_inventory(defines.inventory.chest)
      for _, c in ipairs(inv and inv.get_contents() or {}) do
        contents[c.name] = (contents[c.name] or 0) + c.count
      end
      local out = 0
      for _, t in pairs(storage.trucks or {}) do if t.pool == p then out = out + 1 end end
      local r = advice.pool{cars = contents[motor.CAR] or 0, fuel = motor.fuel_count(contents), tank = p.tank, out = out}
      report(e, r, {"colony-status." .. r.key, r.args[1], r.args[2], r.args[3]})
    end
  end
  -- Haul Stations (#94): whether a trailer is out, waiting, or nearly worn out.
  for _, c in ipairs(list(colony_mod.station_list(colony))) do
    local e = c.entity
    if e and e.valid then
      local r = advice.station{trailers = e.get_item_count(trailer.TRAILER_ITEM), out = c.trailers_out or 0,
        uses_left = trailer.uses_left(c.trailer_wear or 0)}
      report(e, r, {"colony-status." .. r.key, r.args[1], r.args[2], r.args[3]})
    end
  end
  -- Worker-free collectors (#43 wells, #81 salt pans): a full one is production waiting for a hauler.
  for _, w in ipairs(list(colony_mod.well_list(colony))) do
    local e = w.entity
    if e and e.valid then
      local r = advice.collector{count = e.get_item_count(well.ITEM), cap = well.CAP, item = well.ITEM}
      report(e, r, {"colony-status." .. r.key, item(r.args[1]), r.args[2], r.args[3]})
    end
  end
  for _, sp in ipairs(list(colony_mod.salt_pan_list(colony))) do
    local e = sp.entity
    if e and e.valid then
      local r = advice.collector{count = e.get_item_count(salt.ITEM), cap = salt.CAP, item = salt.ITEM}
      report(e, r, {"colony-status." .. r.key, item(r.args[1]), r.args[2], r.args[3]})
    end
  end
  for _, t in ipairs(list(colony_mod.tavern_list(colony))) do
    local e = t.entity
    if e and e.valid then
      local ale = e.get_item_count(recreation.ITEM)
      local r = advice.tavern{ale = ale, houses = t.houses or 0, inspired = t.inspired or 0}
      report(e, r, {"colony-status." .. r.key, r.args[1], r.args[2], r.args[3]})
    end
  end
  -- Theatres (#48 slice B): no ale to report, only the houses/residents Inspired at the last evaluation.
  for _, t in ipairs(list(colony_mod.theatre_list(colony))) do
    local e = t.entity
    if e and e.valid then
      local r = advice.theatre{houses = t.houses or 0, inspired = t.inspired or 0}
      report(e, r, {"colony-status." .. r.key, r.args[1], r.args[2]})
    end
  end
  -- Scenic Plazas (#48 slice B): one line on the first Plaza so the hall keeps its growth/attack status.
  local plazas = colony_mod.plaza_list(colony)
  if #plazas > 0 and plazas[1].entity and plazas[1].entity.valid then
    local count = colony.plaza_count or 0
    local r = advice.plaza{count = count, bonus = plaza.bonus(count)}
    report(plazas[1].entity, r, {"colony-status." .. r.key, r.args[1], r.args[2]})
  end
  for _, p in ipairs(list(colony_mod.platform_list(colony))) do
    local e = p.entity
    if e and e.valid then
      local r = advice.platform{stop = transit.stop_of(p) ~= nil, waiting = transit.waiting_count(colony, p)}
      report(e, r, {"colony-status." .. r.key, r.args[1]})
    end
  end
  for _, c in ipairs(list(colony_mod.canteen_list(colony))) do
    local e = c.entity
    if e and e.valid then
      local meals = 0
      for _, meal in ipairs(colony_mod.MEAL_ITEMS) do meals = meals + e.get_item_count(meal) end
      local r = advice.canteen{meals = meals, commuters = colony.commuters_here or 0, open = colony.deficit or 0}
      report(e, r, {"colony-status." .. r.key, r.args[1], r.args[2]})
    end
  end
  for _, c in ipairs(list(colony_mod.cemetery_list(colony))) do
    local e = c.entity
    if e and e.valid then
      local r = advice.cemetery{graves = c.graves, plots = mortality.CEMETERY_PLOTS}
      report(e, r, {"colony-status." .. r.key, r.args[1], r.args[2]})
    end
  end
  local r, label, icon = hall_status(colony)
  report(colony.hall, r, label, icon)
  sync_alerts(colony, problems)
end

function M.tick(data)
  local colony_id = data and data.colony_id
  if colony_id == nil then return end
  local colony = storage.colonies and storage.colonies[colony_id]
  if type(colony) ~= "table" then return end
  colony.feedback_at = game.tick
  scheduler.after(M.TICKS, "feedback.tick", {colony_id = colony_id})
  if not (colony.hall and colony.hall.valid) then return end
  M.update(colony)
end
scheduler.register("feedback.tick", M.tick)

-- Start the chain for a colony, or restart one that was lost. Safe to call as often as you like.
function M.ensure(colony)
  if not (colony and colony.id) then return end
  if colony.feedback_at and game.tick - colony.feedback_at <= M.TICKS * 2 then return end
  colony.feedback_at = game.tick
  scheduler.after(1, "feedback.tick", {colony_id = colony.id})
end

return M
