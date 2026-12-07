-- The open hut panel must explain a supply-blocked trip, not blame missing sites,
-- whether or not another worker is currently checked out.
local mock = require("tests.mock_factorio")

describe("hut panel supply reasons", function()
  it("a Forester's Hut with an empty chest reports no-inputs ahead of no-sites", function()
    local env = mock.install(); env.reset()
    require("scripts.store").init()
    local gui = require("scripts.gui")
    local work = require("scripts.work")
    local colony_mod = require("scripts.colony")
    local labour = require("scripts.model.labour")

    local hut = {
      entity = {valid = true, name = "colony-forester-hut", unit_number = 300},
      job = "forest", colony_id = 1, limit = 2, workers = {[1] = true}, inflight = {},
    }
    local colony = {id = 1, priority = {}, hall = {valid = false}}
    _G.storage.colonies = {[1] = colony}

    local patched = {
      {work, "site_count", function() return 0 end},
      {work, "hut_inputs_missing", function() return true end},
      {work, "hut_quota_met", function() return false, nil end},
      {work, "hut_tool_availability", function() return 0, 0, nil end},
      {work, "toolsmith_wanted", function() return {} end},
      {colony_mod, "stock_table", function() return {} end},
    }
    local saved = {}
    for i, p in ipairs(patched) do
      saved[i] = p[1][p[2]]
      p[1][p[2]] = p[3]
    end

    local ok, err = pcall(function()
      local def = labour.HUTS["colony-forester-hut"]
      local reason = gui.hut_reason(hut, def, 1, 1)
      eq(reason, "hut-no-inputs")
    end)
    for i, p in ipairs(patched) do p[1][p[2]] = saved[i] end
    if not ok then error(err, 2) end
  end)
end)
