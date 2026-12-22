---@diagnostic disable: missing-fields
-- Militia unit (M3 defence stack, #55). A distinct prototype is MANDATORY: Stage 0 (s19_defence) proved
-- `is_military_target` is prototype-level only (runtime writes are rejected), and the militia wants it TRUE
-- so raid waves path to them. Colonists keep the inherited civilian value.
--
-- The native hitscan attack is reduced to a 1-damage baseline: the real damage is scripted by
-- scripts/militia.lua through LuaEntity:damage() using pure model/militia rules, so engine + script damage do
-- not double-count. `destroy_when_commands_fail = false` stops failed paths into a nest silently deleting
-- the unit (the s19_defence biter contrast).
local militia = table.deepcopy(data.raw["unit"]["colony-colonist"])
militia.name = "colony-militia"
militia.localised_name = {"entity-name.colony-militia"}
militia.max_health = 120
militia.is_military_target = true
militia.allow_run_time_change_of_is_military_target = false
militia.ai_settings = table.deepcopy(data.raw["unit"]["colony-colonist"].ai_settings or {})
militia.ai_settings.destroy_when_commands_fail = false
militia.ai_settings.allow_try_return_to_spawner = false
militia.ai_settings.do_separation = true
-- Keep the civilian distraction cooldown: militia never auto-aggro; engagements are commanded by the adapter.
militia.distraction_cooldown = data.raw["unit"]["colony-colonist"].distraction_cooldown

if militia.attack_parameters then
  local ap = table.deepcopy(militia.attack_parameters)
  if ap.ammo_type then
    -- Factorio reads singleton and array trigger shapes back as arrays. Replace the inherited biter shot
    -- explicitly: a 1-damage baseline, with scripts.militia applying the real weapon damage separately.
    ap.ammo_type.action = {type = "direct",
      action_delivery = {type = "instant",
        target_effects = {type = "damage", damage = {amount = 1, type = "physical"}}}}
  end
  militia.attack_parameters = ap
end

data:extend({militia})
