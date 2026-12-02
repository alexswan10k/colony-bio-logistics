-- SPIKE #11: pollution -> evolution diagnostic gates.
-- /spike run s11_evolution_diag
-- Headless: scripts/headless-spike.sh s11_evolution_diag
--
-- Evidence-only diagnostic for the inconclusive s11 result (evolution did not move after 1M pollute()).
-- Checks map settings/gates that can block pollution-driven evolution, records evolution-factor surfaces
-- immediately after pollute() and again after 600 ticks, and probes the direct escape hatch.
-- No gameplay balance is changed; the spike restores any evolution-factor mutation it makes.
local core = require("scripts.spike.core")

core.register("s11_evolution_diag", {
  issue = 11, auto = true,
  desc = "pollution->evolution gates: map settings, pollutant_type, immediate/delayed evolution readback, escape hatch",
  usage = "",
  run = function(ctx)
    local s = ctx.surface
    local f = game.forces.enemy
    local pos = {x = ctx.position.x, y = ctx.position.y}

    ctx.probe("generate chunks at origin", function()
      s.request_to_generate_chunks(pos, 2)
      s.force_generate_chunk_requests()
      return "generated=" .. tostring(s.is_chunk_generated({0, 0}))
    end)

    -- ---------- gates ----------
    local function gate(label, fn)
      local ok, v = pcall(fn)
      ctx.probe(label, function() if ok then return v end error(tostring(v)) end)
      return ok, v
    end

    gate("map_settings.pollution.enabled", function() return game.map_settings.pollution.enabled end)
    gate("map_settings.enemy_evolution.enabled", function() return game.map_settings.enemy_evolution.enabled end)
    gate("map_settings.enemy_evolution.time_factor", function() return game.map_settings.enemy_evolution.time_factor end)
    gate("map_settings.enemy_evolution.destroy_factor", function() return game.map_settings.enemy_evolution.destroy_factor end)
    gate("map_settings.enemy_evolution.pollution_factor", function() return game.map_settings.enemy_evolution.pollution_factor end)
    gate("surface.pollutant_type", function()
      local pt = s.pollutant_type
      return pt and pt.name or "nil"
    end)
    gate("enemy_force.evolution_factor (current)", function() return f.get_evolution_factor(s) end)

    local pollution_enabled = game.map_settings.pollution.enabled
    local evo_enabled = game.map_settings.enemy_evolution.enabled
    local pollution_factor = game.map_settings.enemy_evolution.pollution_factor
    ctx.check("gates: pollution enabled, enemy_evolution enabled, pollution_factor > 0 (observed)",
      true,
      "pollution.enabled=" .. tostring(pollution_enabled)
        .. " enemy_evolution.enabled=" .. tostring(evo_enabled)
        .. " pollution_factor=" .. tostring(pollution_factor))

    local function evo_snapshot(label)
      local snap = {}
      local function read(name, fn)
        local ok, v = pcall(fn)
        snap[name] = ok and v or ("ERR:" .. tostring(v))
        ctx.probe(label .. " " .. name, function() if ok then return v end error(tostring(v)) end)
        return ok, v
      end
      read("evolution_factor", function() return f.get_evolution_factor(s) end)
      read("by_pollution", function() return f.get_evolution_factor_by_pollution(s) end)
      read("by_time", function()
        local ok, v = pcall(function() return f.get_evolution_factor_by_time(s) end)
        if ok then return v end
        return f.get_evolution_factor_by_time()
      end)
      read("by_killing_spawners", function()
        local ok, v = pcall(function() return f.get_evolution_factor_by_killing_spawners(s) end)
        if ok then return v end
        return f.get_evolution_factor_by_killing_spawners()
      end)
      return snap
    end

    local before = evo_snapshot("before")
    local before_poll = before.by_pollution

    local poll_before = s.get_pollution(pos)
    local ok_poll, err_poll = pcall(function()
      for _ = 1, 100 do s.pollute(pos, 10000) end
    end)
    ctx.check("pollute(100x10000) call succeeded", ok_poll, ok_poll and "1,000,000 requested" or tostring(err_poll))
    local poll_after = s.get_pollution(pos)
    ctx.probe("surface.get_pollution(pos) after 1M pollute()", function() return poll_after end)
    ctx.check("local pollution increased after pollute() (observed)",
      true, "before=" .. tostring(poll_before) .. " after=" .. tostring(poll_after)
        .. " delta=" .. tostring((tonumber(poll_after) or 0) - (tonumber(poll_before) or 0)))

    local immediate = evo_snapshot("immediate")
    local immediate_poll = immediate.by_pollution
    local imm_changed = tonumber(immediate_poll) ~= tonumber(before_poll)
    ctx.check("pollution evolution factor observed immediately after pollute() (same tick, evidence)",
      true, "before=" .. tostring(before_poll) .. " after=" .. tostring(immediate_poll)
        .. " changed=" .. tostring(imm_changed))

    -- Direct escape hatch: can we set pollution evolution factor by API?
    local restore = tonumber(f.get_evolution_factor_by_pollution(s)) or 0
    local target = math.min(restore + 0.01, 1)
    local ok_set, err_set = pcall(function() f.set_evolution_factor_by_pollution(target, s) end)
    local set_mode = "surface"
    if not ok_set then
      ok_set, err_set = pcall(function() f.set_evolution_factor_by_pollution(target) end)
      set_mode = "no-surface"
    end
    local after_set = nil
    if ok_set then after_set = f.get_evolution_factor_by_pollution(s) end
    ctx.probe("set_evolution_factor_by_pollution(+0.01) escape hatch", function()
      if not ok_set then error(tostring(err_set)) end
      return "mode=" .. set_mode .. " target=" .. tostring(target) .. " readback=" .. tostring(after_set)
    end)
    ctx.check("set_evolution_factor_by_pollution escape hatch readback (observed)",
      true, "ok=" .. tostring(ok_set) .. " mode=" .. set_mode
        .. " target=" .. tostring(target) .. " readback=" .. tostring(after_set)
        .. (ok_set and "" or (" err=" .. tostring(err_set))))
    -- Restore mutation so this diagnostic does not change balance/state for later probes.
    pcall(function() f.set_evolution_factor_by_pollution(restore, s) end)
    pcall(function() f.set_evolution_factor_by_pollution(restore) end)

    -- Timing: evolution may be re-derived on EnemySpawner ticks, not immediately on pollute().
    ctx.after(600, function()
      local delayed = evo_snapshot("after_600_ticks")
      local delayed_poll = delayed.by_pollution
      local del_changed = tonumber(delayed_poll) ~= tonumber(before_poll)
      ctx.check("pollution evolution factor observed 600 ticks after pollute() (evidence)",
        true, "before=" .. tostring(before_poll) .. " after=" .. tostring(delayed_poll)
          .. " changed=" .. tostring(del_changed))

      local gates_open = pollution_enabled == true and evo_enabled == true
        and type(pollution_factor) == "number" and pollution_factor > 0
        and s.pollutant_type ~= nil
      if gates_open and not imm_changed and not del_changed then
        ctx.log("FINDING: gates appear open but pollution evolution factor did not change immediately or after 600 ticks; treat as engine/balance evidence, not a same-tick read artifact. Owner-gated: confirm under live gameplay with active enemy spawners.")
      elseif not gates_open then
        ctx.log("FINDING: at least one pollution-evolution gate is closed/absent; see gate probes above.")
      else
        ctx.log("FINDING: pollution evolution factor changed (immediate=" .. tostring(imm_changed)
          .. " delayed=" .. tostring(del_changed) .. "); pollute() is counted under observed gates.")
      end
      ctx.log("Owner-gated: in-game flee behaviour and the full evolution-gate matrix under live gameplay remain unverified by this headless diagnostic.")
      ctx.finish()
    end)
  end,
})
