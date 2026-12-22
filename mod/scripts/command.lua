-- Command Whistle adapter (#58). All rules live in model/command.lua; this file only turns input events into
-- plain data, resolves engine entities, and calls set_command. Events are registered at load time via
-- scripts.events. No per-tick scans: the only recurring work is a 300-tick watchdog while a lease is live.
local events = require("scripts.events")
local scheduler = require("scripts.scheduler")
local work = require("scripts.work")
local model = require("scripts.model.command")
local engine_command = require("scripts.engine_command")  -- shared with the patrol adapter (M3 Stage 3)
local M = {}

local militia_mod   -- injected by scripts.colony via M.bind_militia (cycle-safe)
function M.bind_militia(m) militia_mod = m end

local patrol_mod   -- injected by scripts.colony via M.bind_patrol (cycle-safe, M3 Stage 3)
function M.bind_patrol(p) patrol_mod = p end

M.TOOL = "colony-command-whistle"
M.ORDER_INPUT = "colony-command-order"
M.STOP_INPUT = "colony-command-stop"

local function state()
  storage.command = storage.command or {}
  local s = storage.command
  if type(s.selection) ~= "table" then s.selection = {} end
  if type(s.markers) ~= "table" then s.markers = {} end
  if type(s.owner) ~= "table" then s.owner = {} end
  if type(s.leased) ~= "table" then s.leased = {} end
  return s
end

-- The live entity for a unit number, through the colony registry (no engine object kept in storage).
local function entity_of(un)
  local st = storage.unit_state and storage.unit_state[un]
  local col = st and st.colony_id and storage.colonies and storage.colonies[st.colony_id]
  local e = col and col.colonists and col.colonists[un]
  return e and e.valid and e or nil
end

local function clear_markers(marks)
  if marks == nil then return end
  if type(marks) ~= "table" then
    local ok, valid = pcall(function() return marks.valid end)
    if ok and valid then pcall(function() marks.destroy() end) end
    return
  end
  for _, obj in ipairs(marks) do
    if type(obj) == "table" or type(obj) == "userdata" then
      local ok, valid = pcall(function() return obj.valid end)
      if ok and valid then pcall(function() obj.destroy() end) end
    end
  end
end

local function draw_markers(pi, units)
  if pi == nil then return end
  local s = state()
  clear_markers(s.markers[pi])
  local marks = {}
  for _, un in ipairs(units or {}) do
    local e = entity_of(un)
    if e and e.valid and e.surface ~= nil and e.surface.valid ~= false then
      -- 2.1's draw_circle takes `players` (not `for_player`): only the selecting player sees this circle,
      -- matching the per-player selection in storage.command.
      local ok, obj = pcall(function()
        return rendering.draw_circle{surface = e.surface, target = e, radius = 0.85,
          color = {0.2, 0.9, 0.3, 0.9}, width = 2, filled = false, players = {pi}}
      end)
      if ok and obj then marks[#marks + 1] = obj end
    end
  end
  s.markers[pi] = marks
end

local function clear_carry_sprite(un)
  local sprites = storage.carry_sprites
  if type(sprites) ~= "table" then return end
  local cur = sprites[un]
  if cur == nil then return end
  if type(cur) == "table" then
    local obj = cur.obj or (cur.valid ~= nil and cur) or nil
    if type(obj) == "table" or type(obj) == "userdata" then
      local ok, valid = pcall(function() return obj.valid end)
      if ok and valid then pcall(function() obj.destroy() end) end
    end
  else
    local ok, valid = pcall(function() return cur.valid end)
    if ok and valid then pcall(function() cur.destroy() end) end
  end
  sprites[un] = nil
end

-- A colonist (or militia) that died cannot be commanded any more. mortality.lua calls this on the same
-- on_entity_died that records the death, so a player's selection never keeps a corpse and a lease never
-- outlives its unit. Only the players who actually had the unit get their circles redrawn; everyone else's
-- markers are left alone. work.lua's on_object_destroyed has already returned any carry/gear by now.
local function died(un)
  if not un then return end
  local s = state()
  local out = model.forget_unit(s, un)
  s.selection, s.owner, s.leased = out.selection, out.owner, out.leased
  for _, pi in ipairs(out.changed) do draw_markers(pi, out.selection[pi]) end
  clear_carry_sprite(un)
  work.clear_label(un)
end
M.died = died   -- exposed for the death-cleanup regression test; no functions in storage

-- Militia conversion swaps the live entity to a new unit number. Migrate whistle selection/lease state so the
-- selected unit is not lost and a commanded lease is not stranded on a dead number.
local function renumber(old, new)
  if not old or not new or old == new then return end
  local s = state()
  local out = model.renumber(s, old, new)
  s.selection, s.owner, s.leased = out.selection, out.owner, out.leased
  for _, pi in ipairs(out.changed) do draw_markers(pi, out.selection[pi]) end
end
M.renumber = renumber

local function arm_watchdog()
  local s = state()
  if not next(s.leased) or s.watchdog then return end
  s.watchdog = true
  scheduler.after(model.WATCHDOG_TICKS, "command.watchdog", {})
end

local function abort_active(un, st)
  local intents = model.abort_intents(st)
  -- A commanded colonist can still ACQUIRE goods while leased: work.lua's kill-credit handler
  -- (on_entity_died) keys only on `job == "hunt"`, never on state, so a hunter that shoots under an
  -- Attack-Move order appends meat to the commanded state's `carry`. Same hazard for any future
  -- subsystem that writes carry/car/trailer/site_key into a leased state. Funnel through work.release
  -- exactly as work.assign's normal back-to-work path does (work.lua:2433) so those goods reach the
  -- hall and every claim is undone before the fresh idle state replaces this one.
  if intents.free_hut_slot and st.hut and st.hut.workers then st.hut.workers[un] = nil end
  if intents.clear_carry_sprite then clear_carry_sprite(un) end
  if intents.release_patrol and patrol_mod then patrol_mod.abort(un, st) end
  work.release(st)
  work.clear_label(un)
  -- M3 militia (#55): gear is pure data on unit_state, not an entity inventory. Carry it through the lease
  -- so a returned militia is still armed (abort_intents handed it to the lease; return it to the idle state).
  if intents.release_gear_claim and militia_mod then militia_mod.release_claim(un, st) end
  return intents
end

-- Hand a leased unit back to the workforce. `halt` is true for expiry/disconnect (a command may still be
-- running); completion already halted it, but a stop is harmless and keeps the unit from wandering.
local function release_lease(un, halt)
  if un == nil then return end
  local s = state()
  s.leased[un], s.owner[un] = nil, nil
  local st = storage.unit_state and storage.unit_state[un]
  if not model.is_commanded(st) then return end
  local intents = abort_active(un, st)
  if type(storage.unit_state) ~= "table" then storage.unit_state = {} end
  storage.unit_state[un] = {colony_id = st.colony_id, job = st.job or "idle", state = "idle", gear = intents.gear}
  if halt then
    local e = entity_of(un)
    if not (e and e.valid) and type(un) == "number" then
      local ok, raw = pcall(game.get_entity_by_unit_number, un)
      if ok and raw and raw.valid then e = raw end
    end
    if e and e.valid and e.commandable then
      pcall(function()
        e.commandable.set_command{type = defines.command.stop, ticks_to_wait = 0,
          distraction = defines.distraction.none}
      end)
    end
  end
  if type(st.colony_id) == "number" then
    scheduler.after(1, "command.reassign", {un = un, colony_id = st.colony_id})
  end
end
M.release_lease = release_lease   -- exposed for the s18_command regression case; no functions in storage

scheduler.register("command.reassign", function(d)
  local col = storage.colonies and storage.colonies[d.colony_id]
  if col then work.assign(col, d.un) end
end)

scheduler.register("command.watchdog", function()
  local s = state()
  s.watchdog = false
  local units = model.to_list(s.leased)
  local unit_state = storage.unit_state or {}
  for _, un in ipairs(units) do
    local st = unit_state[un]
    if not model.is_commanded(st) then
      s.leased[un], s.owner[un] = nil, nil
    else
      if model.expired(st, game.tick) then
        release_lease(un, true)
      else
        local e = entity_of(un)
        if not (e and e.valid) then
          release_lease(un, true)   -- ghost lease: entity no longer in the colony registry
        else
          local night = work.is_sleep_time(e.surface)
          if night then
            release_lease(un, true)   -- orders yield to sleep; nightfall takes the unit back
          end
        end
      end
    end
  end
  arm_watchdog()
end)

local function notify(player, pos, key, a, b)
  if not (player and player.valid) then return end
  local p = pos
  if type(p) ~= "table" then p = {x = 0, y = 0} end
  pcall(player.create_local_flying_text, {text = {key, a, b}, position = p})
end

local function cmd_ctx(un, st)
  return {
    is_child = storage.age and storage.age[un] and storage.age[un].stage == "child",
    is_truck = storage.trucks and storage.trucks[un] ~= nil,
    is_commuter = storage.commuters and storage.commuters[un] ~= nil,
    driving = st and st.state == "driving",
  }
end

-- Issue a planned order. Every decision (who is commandable, what to abort, lease length) came from the model.
local function apply(pi, kind, target)
  if pi == nil then return 0, 0 end
  local s = state()
  local units = model.to_list(s.selection[pi])
  local player = game.get_player(pi)
  local player_pos = player and player.valid and player.position or {x = 0, y = 0}
  if #units == 0 then
    notify(player, player_pos, "colony-message.command-none")
    return 0, 0
  end
  if kind ~= model.ORDERS.MOVE and kind ~= model.ORDERS.ATTACK_MOVE and kind ~= model.ORDERS.ATTACK and kind ~= model.ORDERS.STOP then
    -- Unknown kind falls back to a stop command in the model; treat as STOP to avoid a leased stop mismatch.
    kind = model.ORDERS.STOP
  end
  local pos = target and (target.position or target.destination) or player_pos
  pos = {x = tonumber(pos and pos.x) or 0, y = tonumber(pos and pos.y) or 0}
  local unit_state = storage.unit_state or {}

  if kind == model.ORDERS.STOP then
    -- Only leased units are halted. Stopping a colonist mid-haul would strand its trip state, so a stop on a
    -- normally working colonist merely removes it from the selection and leaves work.lua's state machine alone.
    local stopped = 0
    for _, un in ipairs(units) do
      if type(un) == "number" and model.is_commanded(unit_state[un]) then
        release_lease(un, true)
        stopped = stopped + 1
      end
    end
    local old_marks = s.markers[pi]
    s.selection[pi], s.markers[pi] = nil, nil
    clear_markers(old_marks)
    notify(player, pos, "colony-message.command-stopped", stopped)
    return stopped, #units - stopped
  end

  local colonies, jobs, candidates, entities = {}, {}, {}, {}
  for _, un in ipairs(units) do
    local st = unit_state[un]
    if st then
      local e = entity_of(un)
      if e and model.is_colony_unit(e.name) then
        if model.commandable(st, cmd_ctx(un, st)) then
          candidates[#candidates + 1] = un
          colonies[un], jobs[un] = st.colony_id, st.job
          entities[un] = e
        end
      end
    end
  end
  if #candidates == 0 then
    notify(player, pos, "colony-message.command-protected", #units)
    return 0, #units
  end

  local plan = model.plan(candidates, kind, target, game.tick,
    {colonies = colonies, jobs = jobs, owner = pi}) or {}
  local plan_states = plan.states or {}
  local plan_commands = plan.commands or {}
  local label = model.label_for(kind)
  local ordered = 0
  for _, un in ipairs(candidates) do
    local st = unit_state[un]
    local e = entities[un]
    local cmd = plan_commands[un]
    local next_state = plan_states[un]
    if st and e and e.valid and cmd and next_state then
      if cmd.target_un then
        local explicit = target and target.enemy
        if explicit and explicit.valid then
          cmd.target = explicit
        elseif type(cmd.target_un) == "number" then
          local ok, e2 = pcall(game.get_entity_by_unit_number, cmd.target_un)
          if ok and e2 and e2.valid then cmd.target = e2 end
        end
      end
      local resolved = cmd.kind ~= "attack" or (cmd.target and cmd.target.valid)
      local engine = nil
      if not resolved and cmd.kind == "attack" then
        local fallback = model.command_for(model.ORDERS.ATTACK_MOVE, {position = pos, radius = 8})
        local ok_engine, built = pcall(engine_command.to_engine, fallback)
        if ok_engine then engine = built; resolved = true end
      end
      if not engine and resolved then
        local ok_engine, built = pcall(engine_command.to_engine, cmd)
        if ok_engine then engine = built end
      end
      if engine and e.commandable then
        local ok_cmd = pcall(function() e.commandable.set_command(engine) end)
        if ok_cmd then
          local intents = abort_active(un, st)
          next_state.gear = intents.gear
          if type(storage.unit_state) ~= "table" then storage.unit_state = {} end
          storage.unit_state[un] = next_state
          pcall(work.set_label, e, label, true)
          s.leased[un], s.owner[un] = true, pi
          ordered = ordered + 1
        end
      end
    end
  end
  arm_watchdog()
  local noun = kind == model.ORDERS.MOVE and "colony-message.command-move"
    or (kind == model.ORDERS.ATTACK_MOVE and "colony-message.command-attack-move"
      or "colony-message.command-attack")
  notify(player, pos, "colony-message.command-ordered", ordered, {noun})
  return ordered, #units - ordered
end
M.apply = apply   -- exposed for the m3_militia whistle regression case; no functions in storage

local function tool_player(ev)
  if ev.in_gui or ev.player_index == nil then return nil end
  local player = game.get_player(ev.player_index)
  if not (player and player.valid) then return nil end
  local ct = player.controller_type
  if ct ~= defines.controllers.character and ct ~= defines.controllers.god then return nil end
  local stack = player.cursor_stack
  if not (stack and stack.valid_for_read and stack.name == M.TOOL) then return nil end
  return player
end

-- Order at the world position carried by a custom-input event (s18_command proved cursor_position exists).
events.on(M.ORDER_INPUT, function(ev)
  local player = tool_player(ev)
  if not player then return end
  local surface = player.surface
  if not (surface and surface.valid) then return end
  local raw = ev.cursor_position or player.position or {x = 0, y = 0}
  local pos = {x = tonumber(raw.x) or 0, y = tonumber(raw.y) or 0}
  local kind, enemy_un, enemy = model.ORDERS.MOVE, nil, nil
  local okf, found = pcall(function()
    return surface.find_entities_filtered{position = pos,
      radius = model.CLICK_TARGET_RADIUS, force = "enemy",
      type = {"unit", "turret", "unit-spawner"}}
  end)
  local best
  for _, e in ipairs((okf and found) or {}) do
    if e and e.valid and e.position and e.unit_number ~= nil then
      local dx, dy = (e.position.x or 0) - pos.x, (e.position.y or 0) - pos.y
      local d = dx * dx + dy * dy
      if not best or d < best.d or (d == best.d and e.unit_number < best.e.unit_number) then
        best = {d = d, e = e}
      end
    end
  end
  if best and best.e.unit_number then
    kind, enemy, enemy_un = model.ORDERS.ATTACK, best.e, best.e.unit_number
  end
  apply(ev.player_index, kind, {position = pos, enemy_un = enemy_un, enemy = enemy})
end)

events.on(M.STOP_INPUT, function(ev)
  local player = tool_player(ev)
  if not player then return end
  apply(ev.player_index, model.ORDERS.STOP, nil)
end)

-- Selection gestures. The same event family the logistics marker uses; all four raise ev.entities/ev.area.
local function centre(area)
  local a, b = area and area.left_top, area and area.right_bottom
  if type(a) ~= "table" or type(b) ~= "table" then return {x = 0, y = 0} end
  local ax, ay = tonumber(a.x) or 0, tonumber(a.y) or 0
  local bx, by = tonumber(b.x) or 0, tonumber(b.y) or 0
  return {x = (ax + bx) / 2, y = (ay + by) / 2}
end

events.on(defines.events.on_player_selected_area, function(ev)
  if ev.item ~= M.TOOL then return end
  local pi = ev.player_index
  if pi == nil then return end
  local s = state()
  local ids = {}
  for _, e in ipairs(ev.entities or {}) do
    local un = e and e.valid and e.unit_number
    if un and model.is_colony_unit(e.name) then
      local st = (storage.unit_state or {})[un]
      if st and entity_of(un) and model.commandable(st, cmd_ctx(un, st)) then ids[#ids + 1] = un end
    end
  end
  local units = model.select(s.selection[pi], ids, "set")
  s.selection[pi] = units
  draw_markers(pi, units)
  if #units == 0 then
    notify(game.get_player(pi), centre(ev.area), "colony-message.command-none")
  end
end)

events.on(defines.events.on_player_alt_selected_area, function(ev)
  if ev.item ~= M.TOOL or ev.player_index == nil then return end
  apply(ev.player_index, model.ORDERS.MOVE, {position = centre(ev.area)})
end)

events.on(defines.events.on_player_reverse_selected_area, function(ev)
  if ev.item ~= M.TOOL or ev.player_index == nil then return end
  apply(ev.player_index, model.ORDERS.ATTACK_MOVE, {position = centre(ev.area), radius = 8})
end)

events.on(defines.events.on_player_alt_reverse_selected_area, function(ev)
  if ev.item ~= M.TOOL or ev.player_index == nil then return end
  apply(ev.player_index, model.ORDERS.STOP, nil)
end)

-- Completion: work.lua returns early for `commanded` states, so this handler owns the lease.
local RESULT = {}
RESULT[tostring(defines.behavior_result.success)] = "success"
RESULT[tostring(defines.behavior_result.fail)] = "fail"
RESULT[tostring(defines.behavior_result.in_progress)] = "in_progress"
RESULT[tostring(defines.behavior_result.deleted)] = "deleted"

events.on(defines.events.on_ai_command_completed, function(ev)
  if ev.unit_number == nil then return end
  local st = storage.unit_state and storage.unit_state[ev.unit_number]
  if not model.is_commanded(st) then return end
  local result = RESULT[tostring(ev.result)] or "fail"
  if model.after_completion(st, result, game.tick) == "release_to_work" then
    release_lease(ev.unit_number, false)
  end
end)

-- Disconnect: drop every render object and lease that player owned, so nobody is stranded in `commanded`.
local function disconnect(ev)
  local pi = ev.player_index
  if pi == nil then return end
  local s = state()
  local out = model.drop_player(s, pi) or {}
  clear_markers(out.markers_removed)
  s.selection = out.selection or {}
  s.markers = out.markers or {}
  s.owner = out.owner or {}
  local released = out.released or {}
  for _, un in ipairs(released) do release_lease(un, true) end
  if #released > 0 then pcall(game.print, {"colony-message.command-disconnected"}) end
end
events.on(defines.events.on_player_left_game, disconnect)
events.on(defines.events.on_player_removed, disconnect)

-- Destroyed (non-death) units must not linger in selections/leases. mortality.lua handles deaths; this
-- covers the remaining object-destroyed path. died() is idempotent.
events.on(defines.events.on_object_destroyed, function(ev)
  local un = ev.useful_id
  if un and storage.command then died(un) end
end)

return M
