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
end)
