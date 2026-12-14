-- An Armory manned post counts only while its militia actually holds physical gear.
local saved_storage = _G.storage
local saved_defines = _G.defines

local armory = require("scripts.armory")

describe("armory equipped claims", function()
  it("an unarmed and unarmoured militia no longer counts toward the shared aura", function()
    local ok, err = pcall(function()
      _G.defines = {inventory = {chest = 1}}
      _G.storage = {unit_state = {[7] = {job = "militia", state = "militia-hold",
        gear = {source_armory = 1, weapon = "pistol"}}}}

      local a = {entity = {valid = true, unit_number = 1}, equipped = {[7] = true}, limit = 4}
      local colony = {id = 1, colonists = {[7] = {valid = true}}, armories = {[1] = a}}

      eq(armory.equipped_count(colony, a), 1, "weapon held")

      local gear = _G.storage.unit_state[7].gear
      gear.weapon = nil
      gear.armour = nil
      eq(armory.equipped_count(colony, a), 0, "no physical gear held")
    end)

    _G.storage = saved_storage
    _G.defines = saved_defines
    if not ok then error(err, 2) end
  end)

  it("renumber moves an armory equipment claim to the swapped militia unit number", function()
    local ok, err = pcall(function()
      _G.defines = {inventory = {chest = 1}}
      _G.storage = {unit_state = {[77] = {job = "militia", state = "militia-hold",
        gear = {source_armory = 1, weapon_source_armory = 1, weapon = "pistol"}}}}
      local a = {entity = {valid = true, unit_number = 1}, equipped = {[7] = true}, limit = 4}
      local colony = {id = 1, colonists = {[77] = {valid = true}}, armories = {[1] = a}}
      armory.renumber(colony, 7, 77)
      eq(a.equipped[7], nil)
      eq(a.equipped[77], true)
      eq(armory.equipped_count(colony, a), 1)
    end)

    _G.storage = saved_storage
    _G.defines = saved_defines
    if not ok then error(err, 2) end
  end)

  it("keeps an armory claim while a militia is commanded or sleeping, then clears it when dead", function()
    local ok, err = pcall(function()
      _G.defines = {inventory = {chest = 1}}
      _G.storage = {unit_state = {[7] = {job = "militia", state = "commanded",
        gear = {source_armory = 1, weapon_source_armory = 1, weapon = "pistol"}}}}
      local a = {entity = {valid = true, unit_number = 1}, equipped = {[7] = true}, limit = 4}
      local colony = {id = 1, colonists = {[7] = {valid = true}}, armories = {[1] = a}}
      eq(armory.equipped_count(colony, a), 0, "commanded does not count as posted")
      eq(a.equipped[7], true, "claim kept across temporary command lease")

      _G.storage.unit_state[7].state = "sleeping"
      eq(armory.equipped_count(colony, a), 0, "sleeping does not count as posted")
      eq(a.equipped[7], true, "claim kept across night")

      _G.storage.unit_state[7].job = "idle"
      eq(armory.equipped_count(colony, a), 0)
      eq(a.equipped[7], nil, "real demobilisation clears claim")
    end)

    _G.storage = saved_storage
    _G.defines = saved_defines
    if not ok then error(err, 2) end
  end)

  it("an unmanned armory does not issue gear", function()
    local ok, err = pcall(function()
      _G.defines = {inventory = {chest = 1}}
      _G.storage = {unit_state = {}}
      local a = {entity = {valid = true, unit_number = 1, position = {x = 0, y = 0},
        get_inventory = function()
          return {get_contents = function() return {{name = "pistol", count = 1, quality = "normal"}} end}
        end}, equipped = {}, limit = 0}
      local colony = {id = 1, colonists = {}, armories = {[1] = a}}
      local got, grants = armory.gear_source(colony, {x = 0, y = 0}, function(counts)
        if (counts["pistol"] or 0) > 0 then return {{item = "pistol", count = 1}} end
        return {}
      end)
      eq(got, nil, "limit 0 armory must not issue gear")
      eq(#grants, 0)
    end)

    _G.storage = saved_storage
    _G.defines = saved_defines
    if not ok then error(err, 2) end
  end)
end)
