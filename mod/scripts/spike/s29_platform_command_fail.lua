-- SPIKE #4: runtime allow_destroy_when_commands_fail behavior on a space platform.
-- /spike run s29_platform_command_fail
-- Headless: scripts/headless-spike.sh s29_platform_command_fail
--
-- s28_eva_hazards confirms the runtime field name and that it reads/writes false.
-- This slice confirms the actual hazard from #4 comment 1: when the flag is true,
-- the C++ command-failure path destroys the unit; when false, the unit survives an
-- impossible command on a platform. No game code is touched.
local core = require("scripts.spike.core")
local events = require("scripts.events")

local S -- module-local, dev-only spike state

events.on(defines.events.on_ai_command_completed, function(ev)
  if not S then return end
  local rec = S.units[ev.unit_number]
  if rec then
    rec.completions = (rec.completions or 0) + 1
    rec.last_result = tostring(ev.result)
    rec.last_tick = ev.tick
  end
end)

core.register("s29_platform_command_fail", {
  issue = 4, auto = true,
  desc = "platform unit command-fail behavior: observe allow_destroy_when_commands_fail true/false on impossible platform path",
  usage = "",
  run = function(ctx)
    local finished = false
    local function finish()
      if not finished then finished = true; ctx.finish() end
    end

    local force = game.forces.player
    local okp, platform = pcall(function()
      return force.create_space_platform{
        name = "s29-platform-cmdfail", planet = "nauvis", starter_pack = "space-platform-starter-pack"}
    end)
    ctx.check("[platform] created", okp and platform ~= nil, not okp and tostring(platform) or nil)
    if not (okp and platform) then finish(); return end
    pcall(function() platform.apply_starter_pack() end)

    S = {units = {}}

    ctx.after(90, function()
      local surface = platform.surface
      ctx.check("[platform] surface valid", surface ~= nil and surface.valid)
      if not (surface and surface.valid) then finish(); return end

      local origin = platform.hub and platform.hub.valid and platform.hub.position or {x = 0, y = 0}
      local function spawn(dx, dy)
        local pos = surface.find_non_colliding_position("colony-colonist",
          {origin.x + dx, origin.y + dy}, 12, 0.5)
        if not pos then return nil, "no position" end
        local oku, u = pcall(function()
          return surface.create_entity{name = "colony-colonist", position = pos, force = force}
        end)
        if not (oku and u and u.valid) then return nil, not oku and tostring(u) or "nil" end
        S.units[u.unit_number] = {entity = u, completions = 0}
        return u, pos
      end

      local safe, safe_pos = spawn(0, 2)
      ctx.check("[safe] spawned", safe ~= nil and safe.valid, safe_pos)
      local doomed, doomed_pos = spawn(0, -2)
      ctx.check("[doomed] spawned", doomed ~= nil and doomed.valid, doomed_pos)
      if not (safe and safe.valid and doomed and doomed.valid) then finish(); return end

      -- Sanity: runtime field is the 2.0 name and reads false by default.
      ctx.check("[safe] allow_destroy_when_commands_fail default false",
        safe.ai_settings.allow_destroy_when_commands_fail == false,
        "got " .. tostring(safe.ai_settings.allow_destroy_when_commands_fail))
      ctx.check("[doomed] allow_destroy_when_commands_fail default false",
        doomed.ai_settings.allow_destroy_when_commands_fail == false,
        "got " .. tostring(doomed.ai_settings.allow_destroy_when_commands_fail))

      -- Impossible destination: far into empty space, no foundation.
      -- On a platform, distant tiles may be ungenerated; probe safely.
      local bad_dest = {origin.x + 200, origin.y}
      ctx.probe("[dest] tile at impossible destination (may be ungenerated)", function()
        local ok, name = pcall(function() return surface.get_tile(bad_dest).name end)
        if not ok then return "ungenerated/invalid: " .. tostring(name) end
        return name
      end)

      -- safe: keep default false, issue impossible command - should survive.
      safe.commandable.set_command{
        type = defines.command.go_to_location, destination = bad_dest,
        radius = 1, distraction = defines.distraction.none}
      ctx.probe("[safe] command issued (allow_destroy=false)", function() return "ok" end)

      -- doomed: set true, issue same impossible command. #4 comment 1 reports C++ may
      -- destroy units whose commands fail to path; observe actual 2.1 behavior.
      local okw, werr = pcall(function() doomed.ai_settings.allow_destroy_when_commands_fail = true end)
      ctx.check("[doomed] set allow_destroy_when_commands_fail true", okw, not okw and tostring(werr) or nil)
      doomed.commandable.set_command{
        type = defines.command.go_to_location, destination = bad_dest,
        radius = 1, distraction = defines.distraction.none}
      ctx.probe("[doomed] command issued (allow_destroy=true)", function() return "ok" end)

      ctx.after(60 * 20, function()
        if safe.valid then
          local rec = S.units[safe.unit_number] or {}
          ctx.check("[safe] survived impossible command with allow_destroy=false", true,
            "pos=" .. serpent.line(safe.position) .. " completions=" .. tostring(rec.completions)
            .. " last=" .. tostring(rec.last_result))
        else
          ctx.check("[safe] survived impossible command with allow_destroy=false", false, "unit invalid")
        end

        local rec = S.units[doomed.unit_number] or {}
        local detail = "completions=" .. tostring(rec.completions) .. " last=" .. tostring(rec.last_result)
        if doomed.valid then
          detail = "alive pos=" .. serpent.line(doomed.position) .. " " .. detail
        else
          detail = "invalid " .. detail
        end
        -- Diagnostic: record observed behavior; do not assert destruction, as 2.1 behavior may differ.
        ctx.check("[doomed] observed outcome with allow_destroy=true on impossible platform command",
          nil, detail)
        finish()
      end)
    end)
  end,
})
