-- Gear speed overlay: exoskeleton buff must follow militia conversion/demobilize (#69).
local saved_storage = _G.storage

local gear_speed = require("scripts.gear_speed")

describe("gear speed overlay", function()
  it("restores a militia's speed when exoskeleton stock is removed", function()
    local ok, err = pcall(function()
      _G.storage = {gear_speed = {}, colonies = {}, unit_state = {}}
      local colony = {id = 1, hall = {valid = true}, colonists = {}}
      _G.storage.colonies[1] = colony
      local e = {valid = true, name = "colony-militia", speed = 0.2}
      colony.colonists[7] = e
      _G.storage.unit_state[7] = {colony_id = 1, job = "militia", state = "militia-hold",
        gear = {weapon = "colony-rifle"}}
      -- Record was migrated by conversion while exo was active.
      _G.storage.gear_speed[7] = {base = 0.1, applied = 2}

      gear_speed.bind({stock_table = function() return {} end})
      local changed = gear_speed.apply(colony)

      eq(e.speed, 0.1, "militia speed restored to base")
      eq(_G.storage.gear_speed[7], nil, "stale overlay record removed")
      truthy(changed > 0)
    end)

    _G.storage = saved_storage
    if not ok then error(err, 2) end
  end)

  it("applies exoskeleton buff to militia and keeps record", function()
    local ok, err = pcall(function()
      _G.storage = {gear_speed = {}, colonies = {}, unit_state = {}}
      local colony = {id = 1, hall = {valid = true}, colonists = {}}
      _G.storage.colonies[1] = colony
      local e = {valid = true, name = "colony-militia", speed = 0.1}
      colony.colonists[9] = e
      _G.storage.unit_state[9] = {colony_id = 1, job = "militia", state = "militia-hold"}

      gear_speed.bind({stock_table = function() return {["colony-exoskeleton-harness"] = 1} end})
      local changed = gear_speed.apply(colony)

      eq(e.speed, 0.2, "militia gets exo speed")
      eq(_G.storage.gear_speed[9].base, 0.1)
      eq(_G.storage.gear_speed[9].applied, 2)
      truthy(changed > 0)
    end)

    _G.storage = saved_storage
    if not ok then error(err, 2) end
  end)
end)
