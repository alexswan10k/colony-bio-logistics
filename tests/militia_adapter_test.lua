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
