-- Militia's inherited biter attack must not remain a second, full-damage engine hit.
local saved_data = _G.data
local saved_deepcopy = table.deepcopy

local function deepcopy(value)
  if type(value) ~= "table" then return value end
  local out = {}
  for k, v in pairs(value) do out[k] = deepcopy(v) end
  return out
end

describe("militia prototype", function()
  it("replaces inherited attack details with a 1-damage baseline whether triggers are singletons or arrays", function()
    local ok, err = pcall(function()
      table.deepcopy = deepcopy
      local inherited = {
        attack_parameters = {
          type = "projectile",
          ammo_type = {action = {{
            type = "direct",
            action_delivery = {{
              type = "instant",
              target_effects = {{
                type = "damage",
                damage = {amount = 10, type = "physical"},
              }},
            }},
          }}},
        },
        ai_settings = {},
      }
      local data = {raw = {unit = {["colony-colonist"] = inherited}}}
      function data:extend(prototypes) self.extended = prototypes end
      _G.data = data

      dofile("mod/prototypes/militia.lua")
      local m = data.extended[1]
      local action = m.attack_parameters.ammo_type.action
      local delivery = action.action_delivery
      local effect = delivery.target_effects
      eq(action.type, "direct")
      eq(delivery.type, "instant")
      eq(effect.type, "damage")
      eq(effect.damage.amount, 1)
      eq(effect.damage.type, "physical")
      eq(inherited.attack_parameters.ammo_type.action[1].action_delivery[1]
        .target_effects[1].damage.amount, 10, "inherited prototype not mutated")
    end)

    _G.data = saved_data
    table.deepcopy = saved_deepcopy
    if not ok then error(err, 2) end
  end)
end)
