-- Mixed-source militia returns each item to the Armory that supplied it; hall-sourced items return to hall.
local saved_loaded = {}
local function stash(name)
  saved_loaded[name] = package.loaded[name]
  package.loaded[name] = nil
end

local saved_storage = _G.storage
local saved_game = _G.game
local saved_defines = _G.defines

stash("scripts.militia")
stash("scripts.armory")
stash("scripts.work")
stash("scripts.scheduler")
stash("scripts.events")

package.loaded["scripts.work"] = {release = function() end, clear_label = function() end, set_label = function() end}
package.loaded["scripts.scheduler"] = {register = function() end, after = function() end}
package.loaded["scripts.events"] = {on = function() end}

_G.defines = {events = {on_entity_damaged = 1, on_entity_died = 2}, inventory = {chest = 1}}
local militia = require("scripts.militia")

local function inventory(initial)
  local counts = initial or {}
  local inv = {
    counts = counts,
    get_contents = function()
      local out = {}
      for name, count in pairs(counts) do
        if count > 0 then out[#out + 1] = {name = name, count = count, quality = "normal"} end
      end
      return out
    end,
    insert = function(req)
      counts[req.name] = (counts[req.name] or 0) + req.count
      return req.count
    end,
    remove_item = function(req)
      local n = math.min(counts[req.name] or 0, req.count or 1)
      counts[req.name] = (counts[req.name] or 0) - n
      if counts[req.name] <= 0 then counts[req.name] = nil end
      return n
    end,
  }
  return inv
end

describe("militia mixed-source gear return", function()
  it("returns armory-issued and hall-sourced items to their original depots", function()
    local ok, err = pcall(function()
      _G.defines = {events = {on_entity_damaged = 1, on_entity_died = 2}, inventory = {chest = 1}}
      _G.storage = {colonies = {}, unit_state = {}}
      _G.game = {tick = 0}

      local armory_inv = inventory({["light-armor"] = 1})
      local hall_inv = inventory({pistol = 1})
      local armory_entity = {
        valid = true, unit_number = 1, position = {x = 0, y = 0},
        get_inventory = function() return armory_inv end,
        insert = armory_inv.insert, remove_item = armory_inv.remove_item,
      }
      local hall = {
        valid = true, get_inventory = function() return hall_inv end,
        insert = hall_inv.insert, remove_item = hall_inv.remove_item,
      }
      local a = {entity = armory_entity, equipped = {}, inflight = {}, limit = 4}
      local colony = {id = 1, hall = hall, armories = {[1] = a}}
      _G.storage.colonies[1] = colony

      local e = {valid = true, unit_number = 7, position = {x = 1, y = 1}}
      local st = {gear = {}}
      militia.issue_gear(colony, st, e)
      eq(armory_inv.counts["light-armor"], nil, "Armory armour checked out")
      eq(hall_inv.counts.pistol, nil, "hall weapon checked out")

      militia.return_gear(colony, st, 7)
      eq(armory_inv.counts.pistol, nil, "hall weapon not inserted into Armory")
      eq(armory_inv.counts["light-armor"], 1, "Armory armour returned")
      eq(hall_inv.counts.pistol, 1, "hall weapon returned")
      eq(hall_inv.counts["light-armor"], nil, "Armory armour not inserted into hall")
    end)

    for name, value in pairs(saved_loaded) do package.loaded[name] = value end
    _G.storage = saved_storage
    _G.game = saved_game
    _G.defines = saved_defines
    if not ok then error(err, 2) end
  end)
end)
