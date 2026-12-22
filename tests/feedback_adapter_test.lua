-- Feedback regression: supply-gated huts must not claim to work when no recipe can start,
-- even while another worker is checked out.
local saved_loaded = {}
local function stash(name)
  saved_loaded[name] = package.loaded[name]
  package.loaded[name] = nil
end

local saved_defines = _G.defines
local saved_game = _G.game
local saved_storage = _G.storage
local saved_prototypes = _G.prototypes

stash("scripts.feedback")
stash("scripts.scheduler")
stash("scripts.work")
stash("scripts.transit")

package.loaded["scripts.scheduler"] = {register = function() end, after = function() end}

local def = {capacity = 2}
package.loaded["scripts.work"] = {
  hut_info = function() return def, 2, 2, 1 end,
  hut_inputs_missing = function() return true end,
  hut_quota_met = function() return false, nil end,
  hut_tool_availability = function() return 0, 0, nil end,
  toolsmith_wanted = function() return {} end,
  tool_gap = function() return nil end,
  site_count = function() return nil end,
}

package.loaded["scripts.transit"] = {stop_of = function() return nil end, waiting_count = function() return 0 end}

_G.defines = _G.defines or {}
defines.entity_status_diode = {green = 1, yellow = 2, red = 3}
defines.inventory = defines.inventory or {}
defines.inventory.chest = defines.inventory.chest or 1
defines.inventory.crafter_output = defines.inventory.crafter_output or 2
defines.alert_type = defines.alert_type or {custom = 1}
_G.game = {tick = 0}
_G.storage = {unit_state = {}, trucks = {}}
_G.prototypes = {item = {}}

local feedback = require("scripts.feedback")

local function empty(name) return function() return {} end end

describe("feedback adapter", function()
  it("a supply-gated hut reports missing inputs ahead of no-sites when no recipe can start", function()
    local entity = {
      valid = true,
      name = "colony-smokehouse",
      unit_number = 1,
      get_item_count = function() return 0 end,
    }
    local hut = {entity = entity, job = "preserve", limit = 2}
    local colony = {huts = {[1] = hut}, no_site = {[1] = 100}, priority = {}, hall = {valid = false}}

    feedback.bind({
      house_list = empty("house_list"),
      pool_list = empty("pool_list"),
      station_list = empty("station_list"),
      well_list = empty("well_list"),
      salt_pan_list = empty("salt_pan_list"),
      tavern_list = empty("tavern_list"),
      theatre_list = empty("theatre_list"),
      plaza_list = empty("plaza_list"),
      platform_list = empty("platform_list"),
      canteen_list = empty("canteen_list"),
      cemetery_list = empty("cemetery_list"),
      stock_table = function() return {} end,
      live_colonists = function() return 0 end,
      capacity = function() return 0 end,
      total_food = function() return 1 end,
      tower_list = empty("tower_list"),
      MEAL_ITEMS = {},
    })

    feedback.update(colony)
    local label = entity.custom_status and entity.custom_status.label
    eq(label and label[1], "colony-advice.hut-no-inputs")
  end)
end)

package.loaded["scripts.feedback"] = saved_loaded["scripts.feedback"]
package.loaded["scripts.scheduler"] = saved_loaded["scripts.scheduler"]
package.loaded["scripts.work"] = saved_loaded["scripts.work"]
package.loaded["scripts.transit"] = saved_loaded["scripts.transit"]
_G.defines = saved_defines
_G.game = saved_game
_G.storage = saved_storage
_G.prototypes = saved_prototypes
