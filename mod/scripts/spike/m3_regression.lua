-- M3 release regression (#62): one headless run that re-checks the key M3 defence features together.
-- Run: TICKS=12000 scripts/headless-spike.sh m3_regression
--
-- The dedicated feature spikes (m3_armory, m3_militia, m3_patrol, m3_waystation, m1_garrison, s18_command,
-- s19_defence) pin each feature's full story. This one is the release gate: a single map drives every
-- feature through its REAL adapter path, so a later refactor that breaks any one of them turns this spike red.
--
--   * Armory / equip: worker-free depot registers, gear is drawn from the Armory chest (not the hall),
--     restock offers appear, and a manned post contributes the shared structural aura.
--   * Militia / garrison defence: a militia kills a biter through the scripted damage path, and a
--     Watchtower with a posted guard claims territory and projects the same aura.
--   * Patrol post / nest clearing: a patrol post dispatches an armed militia that autonomously clears an
--     isolated biter-spawner with zero scripted strikes from the spike.
--   * Watchtower / waystation territory: watchtower emits territory; a waystation is refused far outside,
--     accepted just outside the boundary, grows the claim, and releases its ring on destruction.
--   * Command whistle / death cleanup: a whistle move order leases a militia, and a real on_entity_died
--     prunes the dead unit from every player's selection and drops its lease immediately.
--
-- [PASS]/[FAIL] are assertions with actionable detail; [OK ]/[ERR] are engine probes.
local core = require("scripts.spike.core")
local scheduler = require("scripts.scheduler")
local colony = require("scripts.colony")
local work = require("scripts.work")
local territory = require("scripts.territory")
local labour = require("scripts.model.labour")
local garrison = require("scripts.model.garrison")
local defence = require("scripts.model.defence")
local armour_model = require("scripts.model.armour")
local militia_model = require("scripts.model.militia")
local command_model = require("scripts.model.command")
local patrol_model = require("scripts.model.patrol")
local waystation_model = require("scripts.model.waystation")
local armory = require("scripts.armory")
local militia = require("scripts.militia")
local patrol = require("scripts.patrol")
local command = require("scripts.command")

local STOP = {type = defines.command.stop, ticks_to_wait = 4294967295, distraction = defines.distraction.none}

core.register("m3_regression", {
  issue = 62, auto = true,
  desc = "M3 release regression: armory/equip, militia/garrison, patrol nest clearing, watchtower/waystation territory, whistle death cleanup",
  usage = "",
  run = function(ctx)
    local finished = false
    local function finish()
      if finished then return end
      finished = true
      ctx.finish()
    end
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
    local function cleanup_area(s, left_top, right_bottom)
      for _, e in ipairs(s.find_entities_filtered{area = {left_top, right_bottom}}) do
        if e.valid and e.type ~= "character" then e.destroy() end
      end
    end

    -- ============ SECTION 1: pure/prototype rules (actionable on mismatch) ============
    ctx.check("[proto] Armory/watchtower/patrol-post/waystation/whistle/militia prototypes exist",
      prototypes.entity["colony-armory"] ~= nil and prototypes.entity["colony-watchtower"] ~= nil
      and prototypes.entity["colony-patrol-post"] ~= nil and prototypes.entity["colony-waystation"] ~= nil
      and prototypes.item["colony-command-whistle"] ~= nil and prototypes.entity["colony-militia"] ~= nil,
      "missing one of: colony-armory colony-watchtower colony-patrol-post colony-waystation colony-command-whistle colony-militia")
    ctx.check("[proto] waystation is a 96-tile territory marker (not a container)",
      prototypes.entity["colony-waystation"] ~= nil
      and prototypes.entity["colony-waystation"].type == "simple-entity-with-owner"
      and prototypes.entity["colony-waystation"].radius_visualisation_specification ~= nil
      and prototypes.entity["colony-waystation"].radius_visualisation_specification.distance == waystation_model.RADIUS,
      "type=" .. tostring(prototypes.entity["colony-waystation"] and prototypes.entity["colony-waystation"].type)
      .. " radius=" .. tostring(prototypes.entity["colony-waystation"]
        and prototypes.entity["colony-waystation"].radius_visualisation_specification
        and prototypes.entity["colony-waystation"].radius_visualisation_specification.distance))
    ctx.check("[proto] watchtower is a guard labour hut and waystation has no labour job",
      labour.HUTS["colony-watchtower"] ~= nil and labour.HUTS["colony-watchtower"].job == "guard"
      and labour.HUTS["colony-waystation"] == nil,
      "watchtower job=" .. tostring(labour.HUTS["colony-watchtower"] and labour.HUTS["colony-watchtower"].job))
    ctx.check("[rules] defence aura and armory targets: 2 posts => 0.2 aura, limit 0 wants nothing",
      defence.aura(2) == 0.2 and defence.aura(0) == 0
      and #armour_model.armory_targets(0) == 0 and #armour_model.armory_targets(2) > 0,
      "aura(2)=" .. tostring(defence.aura(2)) .. " targets(2)=" .. tostring(#armour_model.armory_targets(2)))
    ctx.check("[rules] militia weapon preference is single-sourced and whistle admits militia",
      militia_model.PREFERENCE[1] == garrison.PREFERENCE[1]
      and command_model.is_colony_unit("colony-militia") and command_model.is_colony_unit("colony-colonist")
      and not command_model.is_colony_unit("small-biter"),
      "pref=" .. tostring(militia_model.PREFERENCE[1]))
    ctx.check("[rules] patrol route is deterministic and command forget_unit prunes dead leases", (function()
      local r = patrol_model.route({{id = 20, colony_id = 1, waypoints = {{x = 2, y = 0}}},
        {id = 10, colony_id = 1, waypoints = {{x = 1, y = 0}}}}, 1)
      local out = command_model.forget_unit({selection = {[1] = {7, 9}, [2] = {7}},
        owner = {[7] = 1, [9] = 2}, leased = {[7] = true, [9] = true}}, 7)
      return #r == 2 and r[1].post == 10 and r[2].post == 20
        and table.concat(out.selection[1], ",") == "9" and table.concat(out.selection[2], ",") == ""
        and table.concat(out.changed, ",") == "1,2" and out.leased[7] == nil and out.owner[7] == nil
    end)())

    -- ============ SECTION 2: armory/equip + militia kill + shared aura ============
    local s, p = ctx.surface, ctx.position
    ctx.flat_area(110, "grass-1")
    s.always_day, s.freeze_daytime, s.daytime = true, true, 0
    storage.interval_override = 300

    local hall = build(s, "colony-town-hall", p)
    local c
    for _, col in pairs(storage.colonies) do if col.hall == hall then c = col end end
    if not c then for _, col in pairs(storage.colonies) do c = col end end
    ctx.check("[armory] colony registered at hall", c ~= nil and hall and hall.valid)
    if not c then return finish() end
    c.accept_migrants = false
    hall.insert{name = "raw-fish", count = 400}

    local arm_e = build(s, "colony-armory", {p.x + 2, p.y + 4})
    local inside = build(s, "colony-supply-crate", {p.x + 6, p.y})
    local outside = build(s, "colony-supply-crate", {p.x + 34, p.y})
    local cause = s.create_entity{name = "small-biter", position = {p.x - 30, p.y - 30}, force = "enemy"}
    if cause and cause.valid then cause.commandable.set_command(STOP) end
    ctx.check("[armory] armory + controls built", arm_e and arm_e.valid and inside and inside.valid
      and outside and outside.valid, "armory=" .. tostring(arm_e and arm_e.valid))
    if not (arm_e and arm_e.valid and inside and inside.valid and outside and outside.valid) then return finish() end
    local a = c.armories[arm_e.unit_number]
    ctx.check("[armory] armory registered unmanned by default", a ~= nil and a.limit == 0
      and armory.offer(a, c) == nil and #armory.posts(c) == 0,
      "limit=" .. tostring(a and a.limit))

    local function loss(e)
      local hp0 = e.health
      e.damage(30, "enemy", "physical", cause, cause)
      return hp0 - e.health
    end
    local il0, ol0 = loss(inside), loss(outside)
    ctx.check("[armory] unmanned armory grants no structural protection",
      math.abs(il0 - ol0) < 0.01, string.format("inside %.3f outside %.3f", il0, ol0))

    a.limit = 2
    arm_e.insert{name = "colony-rifle", count = 2}
    arm_e.insert{name = "heavy-armor", count = 2}
    local rifles_before = arm_e.get_item_count("colony-rifle")
    local m1 = militia.spawn(c, {p.x + 4, p.y + 4})
    local m2 = militia.spawn(c, {p.x + 4, p.y + 7})
    ctx.check("[armory] two militia spawned", m1 and m1.valid and m2 and m2.valid)
    if not (m1 and m1.valid and m2 and m2.valid) then return finish() end
    local s1, s2 = storage.unit_state[m1.unit_number], storage.unit_state[m2.unit_number]
    ctx.check("[armory] militia equipped from the armory chest, not the hall",
      s1.gear and s1.gear.weapon == "colony-rifle" and s2.gear and s2.gear.weapon == "colony-rifle"
      and s1.gear.source_armory == arm_e.unit_number and s2.gear.source_armory == arm_e.unit_number
      and arm_e.get_item_count("colony-rifle") == rifles_before - 2,
      "w1=" .. tostring(s1.gear and s1.gear.weapon) .. " w2=" .. tostring(s2.gear and s2.gear.weapon)
      .. " rifles " .. rifles_before .. "->" .. arm_e.get_item_count("colony-rifle"))
    ctx.check("[armory] manned armory creates restock demand and a shared aura post",
      armory.equipped_count(c, a) == 2 and #armory.offer(a, c).demands > 0 and #armory.posts(c) >= 1,
      "equipped=" .. tostring(armory.equipped_count(c, a)))

    local il1, ol1 = loss(inside), loss(outside)
    ctx.check("[armory] manned armory reduces damage inside its aura",
      il1 < ol1 - 0.5, string.format("inside %.3f outside %.3f (expected ratio %.2f)", il1, ol1, 1 - defence.aura(2)))

    -- Militia combat: a biter is killed by the scripted damage path.
    local biter = s.create_entity{name = "small-biter", position = {p.x + 4, p.y + 10}, force = "enemy"}
    if biter and biter.valid then biter.commandable.set_command(STOP) end
    ctx.check("[militia] biter spawned for scripted combat", biter and biter.valid)
    scheduler.after(5, "militia.scan", {un = m1.unit_number})
    scheduler.after(5, "militia.scan", {un = m2.unit_number})
    local fight_t = 0
    local section_watchtower, section_waystation, section_patrol, section_command
    local function fight_poll()
      fight_t = fight_t + 20
      if not (biter and biter.valid) then
        ctx.check("[militia] armed militia killed the biter through the scripted damage path", true,
          "at " .. fight_t .. " ticks")
        return section_watchtower()
      end
      if fight_t > 900 then
        ctx.check("[militia] armed militia killed the biter through the scripted damage path", false,
          "biter alive after " .. fight_t .. " ticks; hp=" .. tostring(biter.health))
        return section_watchtower()
      end
      ctx.after(20, phase(fight_poll))
    end
    ctx.after(60, phase(fight_poll))

    -- ============ SECTION 3: garrison/watchtower defence + territory ============
    local wt_done = false
    section_watchtower = function()
      if wt_done then return end
      wt_done = true
      local wt_pos = {x = p.x + 55, y = p.y}
      cleanup_area(s, {wt_pos.x - 20, wt_pos.y - 20}, {wt_pos.x + 20, wt_pos.y + 20})
      local tower = build(s, "colony-watchtower", wt_pos)
      ctx.check("[garrison] watchtower built and registered as guard hut",
        tower and tower.valid and c.huts[tower.unit_number] and c.huts[tower.unit_number].job == "guard"
        and c.towers[tower.unit_number] == tower,
        "job=" .. tostring(c.huts[tower.unit_number] and c.huts[tower.unit_number].job))
      if not (tower and tower.valid) then return section_waystation() end
      ctx.check("[garrison] watchtower extends territory at its position",
        territory.owner_at(s.index, wt_pos) == c.id,
        "owner=" .. tostring(territory.owner_at(s.index, wt_pos)))

      local th = c.huts[tower.unit_number]
      th.limit = 1
      tower.insert{name = "colony-rifle", count = 1}
      local guard = colony.spawn_colonist(c, {wt_pos.x - 2, wt_pos.y + 2})
      ctx.check("[garrison] guard colonist spawned", guard and guard.valid)
      if not (guard and guard.valid) then return section_waystation() end
      local gun = guard.unit_number
      storage.unit_state[gun] = {colony_id = c.id, state = "idle"}
      c.locks[gun] = "guard"
      colony.reassign_workforce(c)
      work.assign(c, gun)

      local t = 0
      local function guard_poll()
        t = t + 20
        local posted = th.workers and next(th.workers) ~= nil
        if posted then
          ctx.check("[garrison] a real guard was posted at the manned watchtower", true, "at " .. t .. " ticks")
          local posts = armory.posts(c)
          local tower_post = false
          for _, post in ipairs(posts) do if post.key == tower.unit_number then tower_post = true end end
          ctx.check("[garrison] posted watchtower contributes to shared structural aura posts",
            tower_post, "posts=" .. #posts)
          return section_waystation()
        end
        if t > 3600 then
          local gst = storage.unit_state[gun]
          ctx.check("[garrison] a real guard was posted at the manned watchtower", false,
            "not posted after " .. t .. " ticks; rifle=" .. tower.get_item_count("colony-rifle")
            .. " guard_state=" .. tostring(gst and gst.state) .. " guard_job=" .. tostring(gst and gst.job)
            .. " lock=" .. tostring(c.locks[gun]))
          return section_waystation()
        end
        ctx.after(20, phase(guard_poll))
      end
      ctx.after(20, phase(guard_poll))
    end

    -- ============ SECTION 4: waystation territory ============
    local ws_done = false
    section_waystation = function()
      if ws_done then return end
      ws_done = true
      local base = {x = p.x + 220, y = p.y}
      cleanup_area(s, {base.x - 220, base.y - 180}, {base.x + 220, base.y + 180})
      local wh = build(s, "colony-town-hall", base)
      local wc = wh and wh.valid and storage.colonies[territory.owner_at(s.index, base)]
      ctx.check("[waystation] control colony founded", wc ~= nil and wh and wh.valid)
      if not wc then return section_patrol() end
      wc.accept_migrants = false
      local before = #territory.chunks(wc)
      local far = build(s, "colony-waystation", {base.x + 160, base.y})
      ctx.check("[waystation] far-outside waystation is refused", not (far and far.valid))
      local ws_e = build(s, "colony-waystation", {base.x + 72, base.y})
      ctx.check("[waystation] adjacent waystation is built and registered",
        ws_e and ws_e.valid and wc.waystations and wc.waystations[ws_e.unit_number] == ws_e,
        "registered=" .. tostring(wc.waystations and ws_e and wc.waystations[ws_e.unit_number] ~= nil))
      local is_emitter = false
      if ws_e and ws_e.valid then
        for _, em in ipairs(territory.emitters(wc)) do
          if em.entity == ws_e and em.radius == waystation_model.RADIUS then is_emitter = true end
        end
      end
      ctx.check("[waystation] live waystation is a 96-tile emitter that grows territory",
        is_emitter and territory.owner_at(s.index, {base.x + 150, base.y}) == wc.id
        and territory.owner_at(s.index, {base.x + 170, base.y}) == nil
        and #territory.chunks(wc) > before,
        "chunks " .. before .. " -> " .. tostring(#territory.chunks(wc)))
      local ws_un = ws_e and ws_e.unit_number
      if ws_e and ws_e.valid then ws_e.destroy() end
      ctx.after(2, phase(function()
        ctx.check("[waystation] destroying the waystation releases its ring but keeps hall land",
          wc.waystations[ws_un] == nil and territory.owner_at(s.index, {base.x + 150, base.y}) == nil
          and territory.owner_at(s.index, base) == wc.id,
          "ring owner=" .. tostring(territory.owner_at(s.index, {base.x + 150, base.y})))
        section_patrol()
      end))
    end

    -- ============ SECTION 5: patrol post / nest clearing ============
    local patrol_done = false
    section_patrol = function()
      if patrol_done then return end
      patrol_done = true
      local pp = {x = p.x - 180, y = p.y}
      cleanup_area(s, {pp.x - 60, pp.y - 60}, {pp.x + 60, pp.y + 60})
      local ph = build(s, "colony-town-hall", pp)
      local pc = ph and ph.valid and storage.colonies[territory.owner_at(s.index, pp)]
      ctx.check("[patrol] colony founded", pc ~= nil and ph and ph.valid)
      if not pc then return section_command() end
      pc.accept_migrants = false
      ph.insert{name = "raw-fish", count = 200}

      local post = build(s, "colony-patrol-post", {pp.x + 4, pp.y + 4})
      ctx.check("[patrol] patrol post built and registered",
        post and post.valid and pc.patrol_posts and pc.patrol_posts[post.unit_number] ~= nil)
      if not (post and post.valid) then return section_command() end
      patrol.add_waypoint(pc, post.unit_number, {x = pp.x + 8, y = pp.y + 4})
      patrol.add_waypoint(pc, post.unit_number, {x = pp.x + 8, y = pp.y + 10})
      local pm = militia.spawn(pc, {pp.x + 4, pp.y + 5}, {weapon = "colony-rifle"})
      ctx.check("[patrol] armed militia spawned for patrol route",
        pm and pm.valid and storage.unit_state[pm.unit_number].gear
        and storage.unit_state[pm.unit_number].gear.weapon == "colony-rifle")
      if not (pm and pm.valid) then return section_command() end
      pm.destructible = false
      local mun = pm.unit_number
      local nest = s.create_entity{name = "biter-spawner", position = {pp.x + 14, pp.y + 6}, force = "enemy"}
      ctx.check("[patrol] isolated nest spawned in range", nest and nest.valid)
      local nest_hp = nest and nest.valid and nest.health or 0
      local sweeping, t = true, 0
      local function sweep_units()
        if not sweeping then return end
        for _, en in ipairs(s.find_entities_filtered{type = "unit", force = "enemy",
            area = {{pp.x - 30, pp.y - 30}, {pp.x + 40, pp.y + 40}}}) do
          if en.valid then en.destroy() end
        end
        ctx.after(5, sweep_units)
      end
      sweep_units()
      local function patrol_poll()
        t = t + 30
        local rec = pc.patrols and pc.patrols[mun]
        local st = storage.unit_state[mun]
        if not (nest and nest.valid) or nest.health <= 0 then
          sweeping = false
          ctx.check("[patrol] patrol autonomously cleared the isolated nest with no scripted strikes",
            true, "nest " .. nest_hp .. " -> destroyed at " .. t .. " ticks")
          return section_command()
        end
        if t > 2400 then
          sweeping = false
          local diag = "hp=" .. tostring(nest.health) .. " state=" .. tostring(st and st.state)
            .. " target=" .. tostring(rec and rec.target_un)
          ctx.check("[patrol] patrol autonomously cleared the isolated nest with no scripted strikes", false,
            "nest survived after " .. t .. " ticks; " .. diag)
          return section_command()
        end
        ctx.after(30, phase(patrol_poll))
      end
      ctx.after(patrol.DISPATCH_TICKS + 60, phase(function()
        local rec = pc.patrols[mun]
        ctx.check("[patrol] patrol dispatch recruited the armed militia",
          rec ~= nil and patrol_model.is_patrol(storage.unit_state[mun]),
          "state=" .. tostring(storage.unit_state[mun] and storage.unit_state[mun].state))
        ctx.after(30, phase(patrol_poll))
      end))
    end

    -- ============ SECTION 6: command whistle + death cleanup ============
    local command_done = false
    section_command = function()
      if command_done then return end
      command_done = true
      local cp = {x = p.x, y = p.y + 200}
      cleanup_area(s, {cp.x - 40, cp.y - 40}, {cp.x + 40, cp.y + 40})
      local ch = build(s, "colony-town-hall", cp)
      local cc = ch and ch.valid and storage.colonies[territory.owner_at(s.index, cp)]
      ctx.check("[whistle] colony founded", cc ~= nil and ch and ch.valid)
      if not cc then return finish() end
      cc.accept_migrants = false
      ch.insert{name = "raw-fish", count = 200}
      ch.insert{name = "colony-rifle", count = 2}

      local mil = militia.spawn(cc, {cp.x + 3, cp.y}, {weapon = "colony-rifle"})
      ctx.check("[whistle] militia spawned for command", mil and mil.valid)
      if not (mil and mil.valid) then return finish() end
      local mun = mil.unit_number
      storage.command = storage.command or {}
      storage.command.selection = storage.command.selection or {}
      storage.command.selection[1] = {mun}
      local ordered = command.apply(1, command_model.ORDERS.MOVE, {position = {x = cp.x + 12, y = cp.y + 8}})
      local st = storage.unit_state[mun]
      ctx.check("[whistle] move order leased the militia and preserved its gear",
        ordered == 1 and st and st.state == "commanded" and storage.command.leased[mun] == true
        and st.gear and st.gear.weapon == "colony-rifle",
        "ordered=" .. tostring(ordered) .. " state=" .. tostring(st and st.state)
        .. " gear=" .. tostring(st and st.gear and st.gear.weapon))

      -- Death cleanup: real on_entity_died must prune selection and drop lease immediately.
      local dead = colony.spawn_colonist(cc, {cp.x - 4, cp.y - 3})
      ctx.check("[whistle] colonist spawned for death-cleanup case", dead and dead.valid)
      if dead and dead.valid then
        local dun = dead.unit_number
        local sentinel = 99999999   -- unresolvable: avoids draw_circle{players={2}} in headless
        storage.command.selection[1] = {dun}
        storage.command.selection[2] = {dun, sentinel}
        storage.command.leased[dun], storage.command.owner[dun] = true, 1
        storage.unit_state[dun] = {colony_id = cc.id, job = "hunt", state = "commanded",
          until_tick = game.tick + 3600}
        dead.die()
        ctx.check("[whistle] real death prunes selection and lease immediately",
          #storage.command.selection[1] == 0 and #storage.command.selection[2] == 1
          and storage.command.selection[2][1] == sentinel
          and storage.command.leased[dun] == nil and storage.command.owner[dun] == nil,
          "p1=" .. #storage.command.selection[1]
          .. " p2=" .. table.concat(storage.command.selection[2], ","))
      end

      -- Clean up the commanded militia lease so it doesn't leak into later tests; keep its gear.
      command.release_lease(mun, true)
      ctx.check("[whistle] lease release returns militia to a non-commanded state",
        not command_model.is_commanded(storage.unit_state[mun]),
        "state=" .. tostring(storage.unit_state[mun] and storage.unit_state[mun].state))
      finish()
    end
  end,
})
