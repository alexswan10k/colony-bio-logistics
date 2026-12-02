-- SPIKE #68: EVA crew / airlock / platform hazards.
-- /spike run s28_eva_hazards
-- Headless: scripts/headless-spike.sh s28_eva_hazards
--
-- Pins the engine facts called out by #68 and #4 before any EVA unit-swap is built:
--  1. Runtime ai_settings field name: allow_destroy_when_commands_fail is the live field;
--     destroy_when_commands_fail is the prototype name and is NOT a runtime field (s19 re-check).
--  2. Unit entity prototypes do not carry ItemPrototype.weight; colonists have no item prototype.
--  3. Colonist collision_mask layers on 2.0 (is empty_space present? ground-tile?).
--  4. A colonist placed on space-platform-foundation stays on it (s04 baseline), and the tile
--     below it is the foundation tile.
--  5. Destroying the foundation tile under a unit: does the unit die, get teleported, or stay?
--     (This is the #68 "emergency-swap to EVA if foundation tile under an indoor unit is destroyed"
--     hazard - we record what actually happens.)
--  6. request_to_generate_chunks / force_generate_chunk_requests are callable on a platform surface.
--  7. Ghost revive{raise_revive=true} works on a platform surface (relevant to EVA ghost-repair).
--  8. Platform surface reports platform ~= nil and planet == nil (s22 baseline, re-checked).
--
-- No game code is touched. Risky calls go through ctx.probe.
local core = require("scripts.spike.core")

core.register("s28_eva_hazards", {
  issue = 68, auto = true,
  desc = "EVA hazards: ai_settings name, unit weight, collision mask, foundation-tile loss under unit, chunk gen, ghost revive on platform",
  usage = "",
  run = function(ctx)
    local finished = false
    local function finish()
      if not finished then finished = true; ctx.finish() end
    end

    local force = game.forces.player
    local s_nauvis = ctx.surface
    local p = ctx.position

    -- ------------------------------------------------------------ prototype facts
    local proto = prototypes.entity["colony-colonist"]
    ctx.check("[proto] colony-colonist prototype exists", proto ~= nil)
    if proto then
      ctx.probe("[proto] ai_settings.destroy_when_commands_fail (prototype field)", function()
        local a = proto.ai_settings
        return a and tostring(a.destroy_when_commands_fail) or "no ai_settings"
      end)
      ctx.probe("[proto] entity weight field", function()
        local ok, w = pcall(function() return proto.weight end)
        return ok and ("weight=" .. tostring(w)) or ("no weight field: " .. tostring(w))
      end)
      ctx.probe("[proto] collision_mask", function()
        local ok, cm = pcall(function() return proto.collision_mask end)
        if not ok then return "err: " .. tostring(cm) end
        if type(cm) ~= "table" then return tostring(cm) end
        local layers = cm.layers or cm
        local keys = {}
        for k, v in pairs(layers) do
          if v then keys[#keys + 1] = tostring(k) end
        end
        table.sort(keys)
        return "layers={" .. table.concat(keys, ",") .. "}"
      end)
      ctx.probe("[proto] collision_box", function()
        local ok, cb = pcall(function() return proto.collision_box end)
        if not ok then return "err: " .. tostring(cb) end
        return serpent.line(cb)
      end)
    end

    ctx.probe("[proto] colony-colonist has no item prototype", function()
      return tostring(prototypes.item["colony-colonist"] == nil)
    end)
    ctx.probe("[proto] colony-eva-jetpack item weight", function()
      local ip = prototypes.item["colony-eva-jetpack"]
      if not ip then return "no item prototype" end
      local ok, w = pcall(function() return ip.weight end)
      return ok and ("weight=" .. tostring(w)) or ("err: " .. tostring(w))
    end)

    -- ------------------------------------------------------------ nauvis runtime ai_settings
    do
      local pos = s_nauvis.find_non_colliding_position("colony-colonist", p, 16, 0.5) or p
      local unit = s_nauvis.create_entity{name = "colony-colonist", position = pos, force = force}
      ctx.check("[nauvis] colonist spawned", unit ~= nil and unit.valid)
      if unit and unit.valid then
        local ais = unit.ai_settings
        ctx.check("[nauvis] ai_settings readable", ais ~= nil)
        if ais then
          ctx.check("[nauvis] allow_destroy_when_commands_fail == false",
            ais.allow_destroy_when_commands_fail == false,
            "got " .. tostring(ais.allow_destroy_when_commands_fail))
          ctx.probe("[nauvis] destroy_when_commands_fail runtime field", function()
            local ok, v = pcall(function() return ais.destroy_when_commands_fail end)
            return ok and ("read " .. tostring(v)) or ("no field: " .. tostring(v))
          end)
          ctx.probe("[nauvis] allow_destroy_when_commands_fail writable", function()
            local old = ais.allow_destroy_when_commands_fail
            local ok, err = pcall(function() ais.allow_destroy_when_commands_fail = true end)
            local now = ais.allow_destroy_when_commands_fail
            ais.allow_destroy_when_commands_fail = old
            return (ok and "ok" or ("err:" .. tostring(err))) .. " old=" .. tostring(old) .. " now=" .. tostring(now)
          end)
        end
        unit.destroy()
      end
    end

    -- ------------------------------------------------------------ platform
    local okp, platform = pcall(function()
      return force.create_space_platform{
        name = "s28-eva-hazards", planet = "nauvis", starter_pack = "space-platform-starter-pack"}
    end)
    ctx.check("[platform] created", okp and platform ~= nil, not okp and tostring(platform) or nil)
    if not (okp and platform) then finish(); return end
    pcall(function() platform.apply_starter_pack() end)

    -- Give the platform a tick to settle; most probes can run now but we defer tile-dependent ones.
    ctx.after(60, function()
      local surface = platform.surface
      ctx.check("[platform] surface valid", surface ~= nil and surface.valid)
      if not (surface and surface.valid) then finish(); return end

      ctx.check("[platform] surface.platform ~= nil", surface.platform ~= nil)
      ctx.probe("[platform] surface.planet", function()
        return surface.planet and surface.planet.name or "nil"
      end)
      ctx.probe("[platform] surface.name", function() return surface.name end)

      -- chunk generation API (hazard #68/#4)
      ctx.probe("[platform] request_to_generate_chunks", function()
        surface.request_to_generate_chunks({0, 0}, 2)
        return "ok"
      end)
      ctx.probe("[platform] force_generate_chunk_requests", function()
        surface.force_generate_chunk_requests()
        return "ok"
      end)

      local origin = platform.hub and platform.hub.valid and platform.hub.position or {x = 0, y = 0}
      local tiles = surface.find_tiles_filtered{name = "space-platform-foundation",
        area = {{origin.x - 16, origin.y - 16}, {origin.x + 16, origin.y + 16}}, limit = 20}
      ctx.check("[platform] found foundation tiles", #tiles > 0, "count=" .. #tiles)
      if #tiles == 0 then finish(); return end

      local tile_pos = tiles[1].position
      local spawn_pos = surface.find_non_colliding_position("colony-colonist", tile_pos, 8, 0.5)
      ctx.check("[platform] non-colliding position on foundation", spawn_pos ~= nil,
        spawn_pos and serpent.line(spawn_pos) or "nil")

      local unit
      if spawn_pos then
        local oku, u = pcall(function()
          return surface.create_entity{name = "colony-colonist", position = spawn_pos, force = force}
        end)
        ctx.check("[platform] colonist created on platform", oku and u ~= nil and u.valid,
          not oku and tostring(u) or (u and u.name or "nil"))
        if oku and u and u.valid then unit = u end
      end

      if unit and unit.valid then
        local ais = unit.ai_settings
        ctx.check("[platform] ai_settings.allow_destroy_when_commands_fail == false",
          ais ~= nil and ais.allow_destroy_when_commands_fail == false,
          "got " .. tostring(ais and ais.allow_destroy_when_commands_fail))
        ctx.probe("[platform] colonist tile at spawn", function()
          local t = surface.get_tile(unit.position)
          return t and t.name or "nil"
        end)
      end

      -- Ghost revive on platform (relevant to EVA ghost-repair bypassing bots)
      do
        local gp = surface.find_non_colliding_position("wooden-chest", origin, 8, 0.5) or origin
        local okg, ghost = pcall(function()
          return surface.create_entity{name = "entity-ghost", inner_name = "wooden-chest",
            position = gp, force = force}
        end)
        ctx.check("[platform] ghost created", okg and ghost ~= nil and ghost.valid,
          not okg and tostring(ghost) or nil)
        if okg and ghost and ghost.valid then
          local okr, revived = pcall(function()
            return ghost.revive{raise_revive = true}
          end)
          ctx.probe("[platform] ghost.revive{raise_revive=true}", function()
            if not okr then error(tostring(revived)) end
            local ents = revived and revived[2]
            local e = ents and ents[1]
            return "ok revived=" .. tostring(e and e.valid and e.name or "nil")
          end)
        end
      end

      -- Hazard: destroy foundation tile under a unit.
      -- We place a unit on a known foundation tile, then remove that tile and observe.
      ctx.after(30, function()
        -- find a fresh foundation tile
        local tiles2 = surface.find_tiles_filtered{name = "space-platform-foundation",
          area = {{origin.x - 16, origin.y - 16}, {origin.x + 16, origin.y + 16}}, limit = 30}
        local victim_pos = nil
        for _, t in ipairs(tiles2) do
          local np = surface.find_non_colliding_position("colony-colonist", t.position, 1, 0.2)
          if np then
            -- close enough to the tile center to be "on" it
            local dx, dy = np.x - (t.position.x + 0.5), np.y - (t.position.y + 0.5)
            if dx * dx + dy * dy < 0.6 then victim_pos = {np = np, tile = t.position}; break end
          end
        end
        if not victim_pos then
          ctx.log("[platform] could not find a tile-center spawn for foundation-removal probe")
          finish(); return
        end

        local okv, victim = pcall(function()
          return surface.create_entity{name = "colony-colonist", position = victim_pos.np, force = force}
        end)
        ctx.check("[platform] victim colonist created", okv and victim ~= nil and victim.valid,
          not okv and tostring(victim) or nil)
        if not (okv and victim and victim.valid) then finish(); return end

        local before_tile = surface.get_tile(victim.position).name
        ctx.log("[platform] before tile removal: unit.valid=" .. tostring(victim.valid) .. " tile=" .. before_tile)

        local okd, derr = pcall(function()
          surface.set_tiles({{name = "empty-space", position = victim_pos.tile}}, true)
        end)
        ctx.probe("[platform] set_tiles foundation->empty-space under unit", function()
          if not okd then error(tostring(derr)) end
          return "ok"
        end)

        ctx.after(30, function()
          local alive = victim.valid
          local detail = "alive=" .. tostring(alive)
          if alive then
            detail = detail .. " pos=" .. serpent.line(victim.position)
              .. " tile=" .. surface.get_tile(victim.position).name
          else
            detail = detail .. " unit became invalid (destroyed/removed)"
          end
          ctx.log("[platform] after tile removal: " .. detail)
          ctx.check("[platform] unit survived foundation removal or was handled (observed, not asserted)",
            nil, detail)
          finish()
        end)
      end)
    end)
  end,
})
