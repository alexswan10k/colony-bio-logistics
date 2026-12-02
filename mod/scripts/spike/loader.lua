-- Loads all feasibility spikes. scripts/package.sh --release replaces this file with an empty stub.
require("scripts.spike.core")
for _, m in ipairs({
  "s01_units", "s02_trains", "s03_cars", "s04_platform", "s05_pod", "s06_tiles",
  "s07_territory", "s08_registry", "s09_crates", "s10_work", "s11_biters", "s11_evolution_diag", "s12_wildlife", "s13_science", "s14_circuit", "s15_spoil", "m1_colony", "m1_food", "m1_persist",
  "m1_bench", "m1_desirability", "m1_blueprint", "m1_motor", "m1_tavern", "m1_rail", "m1_death", "m1_shelter", "m1_commute", "m1_illness",
  "m1_stats", "m1_breed", "m1_migrant", "m1_garrison", "m1_haul_dist", "m1_material", "m1_haul_station",
  "m1_tech", "m1_forest", "m2_ledger", "m2_cold", "m2_tower", "s16_links", "m2_specialization", "m3_turret",
  "s17_gleba", "m2_gleba", "s18_command", "s19_defence", "m3_militia", "m3_armory", "m3_patrol", "m2_tourism", "m2_link",
  "s20_inspired_research", "m2_recreation", "s21_gleba_spores", "m4_swamp_fever", "s22_dome", "s23_dome_build",
  "s24_dome_platform", "m4_dome", "m4_gear", "s26_eva_repair", "s27_launch_probe", "s28_eva_hazards", "s29_platform_command_fail", "m3_waystation",
  "m4_vulcanus_heat", "m2_regression", "m4_release_regression", "m3_regression",
}) do
  require("scripts.spike." .. m)
end
