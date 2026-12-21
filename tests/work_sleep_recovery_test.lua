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

  it("recovers a sleeping colonist when sleep_check finds the house gone", function()
    local env = mock.install()
    env = env.reset()
    require("scripts.store").init()
    local work = require("scripts.work")
    work.bind({house_of_colonist = function() return nil end})

    local assigned = nil
    local real_assign = work.assign
    work.assign = function(colony, un) assigned = {colony = colony, un = un} end

    local e = {
      valid = true,
      unit_number = 42,
      position = {x = 1, y = 2},
      surface = {name = "nauvis", index = 1, daytime = 0.5, dark = true},
      destructible = false,
      commandable = { set_command = function() end },
    }

    local colony = {id = 1, colonists = {[42] = e}}
    storage.colonies[1] = colony
    storage.unit_state[42] = {colony_id = 1, job = "chop", state = "sleeping", house = {valid = false}}
    storage.unit_labels[42] = {obj = {valid = true, destroy = function() end, text = "going to bed 🏠"}, mode = "always"}
    storage.carry_sprites[42] = {obj = {valid = true, destroy = function() end}}

    storage.scheduled[game.tick] = {{handler = "work.sleep_check", data = {un = 42}}}
    env.fire(defines.events.on_tick, {tick = game.tick})

    local st = storage.unit_state[42]
    eq(st.state, "idle", "state should be idle, not fake sleeping")
    eq(st.house, nil, "stale house ref should be cleared")
    eq(e.destructible, true, "colonist should be vulnerable")
    truthy(assigned, "assign should be called")
    eq(assigned.un, 42)
    eq(storage.unit_labels[42], nil, "label should be cleared")
    eq(storage.carry_sprites[42], nil, "carry sprite should be cleared")

    work.assign = real_assign
  end)

  it("normalizes a to_bed colonist when sleep_check preempts with a valid house", function()
    local env = mock.install()
    env = env.reset()
    require("scripts.store").init()
    local work = require("scripts.work")

    local assigned = 0
    local real_assign = work.assign
    work.assign = function() assigned = assigned + 1 end

    local stop_cmd = nil
    local e = {
      valid = true,
      unit_number = 42,
      position = {x = 1, y = 2},
      surface = {name = "nauvis", index = 1, daytime = 0.5, dark = true},
      destructible = true,
      commandable = { set_command = function(cmd) stop_cmd = cmd end },
    }
    e.teleport = function(pos) e.position = {x = pos.x or pos[1], y = pos.y or pos[2]} end

    local house = {valid = true, position = {x = 10, y = 20}, surface = e.surface}
    local colony = {id = 1, colonists = {[42] = e}}
    storage.colonies[1] = colony
    storage.unit_state[42] = {colony_id = 1, job = "chop", state = "to_bed", house = house}
    storage.unit_labels[42] = {obj = {valid = true, destroy = function() end, text = "going to bed 🏠"}, mode = "always"}
    storage.carry_sprites[42] = {obj = {valid = true, destroy = function() end}}

    storage.scheduled[game.tick] = {{handler = "work.sleep_check", data = {un = 42}}}
    env.fire(defines.events.on_tick, {tick = game.tick})

    local st = storage.unit_state[42]
    eq(st.state, "sleeping", "to_bed should be normalized to sleeping")
    eq(st.house, house, "house ref should remain")
    eq(e.destructible, false, "colonist should be asleep/indestructible")
    eq(storage.unit_labels[42], nil, "going-to-bed label should be cleared")
    eq(storage.carry_sprites[42], nil, "carry sprite should be cleared")
    eq(assigned, 0, "assign should not be called")
    truthy(stop_cmd, "stop command should be issued")

    work.assign = real_assign
  end)
end)
