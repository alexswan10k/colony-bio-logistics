-- Adapter regression: an unarmed militia must keep checking until a replacement weapon reaches stock.
local saved_loaded = {}
local function stash(name)
  saved_loaded[name] = package.loaded[name]
  package.loaded[name] = nil
end

local saved_defines = _G.defines
local saved_storage = _G.storage
local saved_game = _G.game

stash("scripts.militia")
stash("scripts.scheduler")
stash("scripts.work")
stash("scripts.armory")
stash("scripts.events")

local scheduled = {}
local handlers = {}

package.loaded["scripts.scheduler"] = {
  register = function(name, fn) handlers[name] = fn end,
  after = function(delta, name, data)
    scheduled[#scheduled + 1] = {delta = delta, name = name, data = data}
  end,
}

package.loaded["scripts.work"] = {
  assign = function() end,
  clear_label = function() end,
  command_attack = function() end,
  is_sleep_time = function() return false end,
  release = function() end,
  set_label = function() end,
}

package.loaded["scripts.armory"] = {}

local event_handlers = {}
package.loaded["scripts.events"] = {on = function(ev, fn) event_handlers[ev] = fn end}

_G.defines = _G.defines or {}
defines.events = defines.events or {}
defines.events.on_entity_damaged = "on_entity_damaged"
defines.events.on_entity_died = "on_entity_died"
defines.inventory = defines.inventory or {}
defines.inventory.chest = defines.inventory.chest or 1

local militia = require("scripts.militia")

describe("militia adapter", function()
  it("an unarmed militia rechecks stock until a replacement weapon arrives", function()
    scheduled = {}

    local contents = {}
    local hall = {
      valid = true,
      get_inventory = function() return {get_contents = function() return contents end} end,
      remove_item = function(req)
        for i, stack in ipairs(contents) do
          if stack.name == req.name and stack.count > 0 then
            stack.count = stack.count - (req.count or 1)
            if stack.count <= 0 then table.remove(contents, i) end
            return req.count or 1
          end
        end
        return 0
      end,
      insert = function() end,
    }

    local e = {
      valid = true,
      name = "colony-militia",
      unit_number = 1,
      position = {x = 0, y = 0},
      force = "player",
      surface = {find_entities_filtered = function() return {} end},
    }
    local st = {colony_id = 1, job = "militia", state = "militia-hold", gear = {}}
    local colony = {id = 1, colonists = {[1] = e}, hall = hall}

    _G.storage = {colonies = {[1] = colony}, unit_state = {[1] = st}}
    _G.game = {tick = 0}

    handlers["militia.scan"]({un = 1})
    eq(st.gear.weapon, nil, "no weapon in stock")
    truthy(handlers["militia.scan"], "militia.scan registered")

    local retry
    for _, job in ipairs(scheduled) do
      if job.name == "militia.scan" then retry = job; break end
    end
    truthy(retry, "an unarmed militia schedules another scan")

    contents[#contents + 1] = {name = "pistol", count = 1, quality = "normal"}
    handlers["militia.scan"](retry.data)
    eq(st.gear.weapon, "pistol", "replacement weapon is picked up on the next scan")
  end)

  it("patrol strike deals damage without spending engagement wear/ammo", function()
    scheduled = {}
    local hall = {
      valid = true,
      get_inventory = function() return {get_contents = function() return {} end} end,
      remove_item = function() return 0 end,
      insert = function() end,
    }

    local e = {
      valid = true, name = "colony-militia", unit_number = 2,
      position = {x = 0, y = 0}, force = "player",
      surface = {find_entities_filtered = function() return {} end},
    }
    local target = {valid = true, health = 100, position = {x = 1, y = 0}, damage = function() end}
    local st = {colony_id = 1, job = "militia", state = "patrol-engage",
      gear = {weapon = "colony-bow", uses = 2, ammo_count = 0}}
    local colony = {id = 1, colonists = {[2] = e}, hall = hall}
    _G.storage = {colonies = {[1] = colony}, unit_state = {[2] = st}}
    _G.game = {tick = 0}

    local ok = militia.patrol_strike(colony, 2, st, target)
    truthy(ok, "strike lands in range")
    eq(st.gear.uses, 2, "a strike does not consume per-hit wear")
    eq(st.gear.weapon, "colony-bow", "weapon remains after strike")

    militia.spend_engagement(colony, st)
    eq(st.gear.uses, 3, "engagement end spends one use")
  end)

  it("ends a militia fight when the target leaves the local range", function()
    scheduled = {}
    local hall = {
      valid = true,
      get_inventory = function() return {get_contents = function() return {} end} end,
      remove_item = function() return 0 end,
      insert = function() end,
    }
    local e = {
      valid = true, name = "colony-militia", unit_number = 3,
      position = {x = 0, y = 0}, force = "player",
      surface = {find_entities_filtered = function() return {} end},
      commandable = {set_command = function() end},
    }
    local target = {valid = true, health = 100, position = {x = 100, y = 0}, damage = function() end}
    local st = {colony_id = 1, job = "militia", state = "militia-fight",
      gear = {weapon = "colony-bow", uses = 2, ammo_count = 0}, site = target, attempts = 1}
    local colony = {id = 1, colonists = {[3] = e}, hall = hall}
    _G.storage = {colonies = {[1] = colony}, unit_state = {[3] = st}}
    _G.game = {tick = 0}

    handlers["militia.strike"]({un = 3})
    eq(st.state, "militia-hold", "fight ends when target is out of range")
    eq(st.site, nil, "target cleared")
    eq(st.gear.uses, 3, "engagement spend happens once on disengage")
  end)
end)

-- Leave the shared test process as we found it.
package.loaded["scripts.militia"] = saved_loaded["scripts.militia"]
package.loaded["scripts.scheduler"] = saved_loaded["scripts.scheduler"]
package.loaded["scripts.work"] = saved_loaded["scripts.work"]
package.loaded["scripts.armory"] = saved_loaded["scripts.armory"]
package.loaded["scripts.events"] = saved_loaded["scripts.events"]
_G.defines = saved_defines
_G.storage = saved_storage
_G.game = saved_game
