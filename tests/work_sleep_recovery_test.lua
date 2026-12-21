local mock = require("tests.mock_factorio")

describe("work sleep recovery", function()
  it("recovers a to_bed colonist immediately when the house is gone on arrival", function()
    local env = mock.install()
    env = env.reset()
    require("scripts.store").init()
    local work = require("scripts.work")

    local assigned = nil
    local real_assign = work.assign
    work.assign = function(colony, un) assigned = {colony = colony, un = un} end

    local e = {
      valid = true,
      unit_number = 42,
      position = {x = 1, y = 2},
      surface = {name = "nauvis", index = 1, daytime = 0.5, dark = true},
      destructible = true,
      commandable = { set_command = function() end },
    }

    local colony = {id = 1, colonists = {[42] = e}, priority = {}, job_targets = {}, quotas = {}, ratings = {}, overflow = {}}
    storage.colonies[1] = colony
    storage.unit_state[42] = {colony_id = 1, job = "chop", state = "to_bed", house = {valid = false}}
    storage.unit_labels[42] = {obj = {valid = true, destroy = function() end, text = "going to bed 🏠"}, mode = "always"}
    storage.carry_sprites[42] = {obj = {valid = true, destroy = function() end}}

    env.fire(defines.events.on_ai_command_completed, {unit_number = 42})

    local st = storage.unit_state[42]
    eq(st.state, "idle", "state should be idle, not fake sleeping")
    eq(st.house, nil, "stale house ref should be cleared")
    eq(e.destructible, true, "colonist should be vulnerable")
    truthy(assigned, "assign should be called")
    eq(assigned.un, 42)
    eq(storage.carry_sprites[42], nil, "carry sprite should be cleared")

    work.assign = real_assign
  end)
end)
