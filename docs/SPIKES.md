# Feasibility spike runbook (milestone M0)

All spikes are in `mod/scripts/spike/`. Setup once: `scripts/link-dev.sh`, launch from Steam, new Space Age map, enable cheats if wanted (`/c game.player.cheat_mode=true`).
Reports: chat + `script-output/colony-spikes/<spike>.txt`. Each line is `[PASS]/[FAIL]/[????]` (judgement needed) or `[OK ]/[ERR]` (raw API probe — **an [ERR] is a finding**, not a harness failure). `[PROF]` lines give Lua cost.
After a run: `scripts/collect-results.sh`, then `scripts/post-results.sh spike-results/<ts>/<spike>.txt` posts it to the right issue.
`/spike list` lists everything. If the game won't load, untick startup setting **Spike prototypes** and report which prototype broke.

| Spike | Issue | Command | Where to stand | Decides |
|---|---|---|---|---|
| s05_pod | #5 | `/spike run s05_pod` | anywhere (headless ok) | Can pods keep tags+spoil; refresh recipe behaviour |
| s09_crates | #9 | `/spike run s09_crates` | anywhere (headless ok) | Real logistic-container vs custom crate |
| s02_trains | #2 | `/spike run s02_trains` | flat-ish ground | Can anything ride a coach → abstract commuting? |
| s03_cars | #3 | `/spike run s03_cars` | open ground | Keep/cut colonist-driven cars |
| s04_platform | #4 | `/spike run s04_platform` | anywhere | Units on platforms: M4 viability |
| s06_tiles | #6 | `/spike run s06_tiles 32` | coast + forest | Fertility table, scan costs |
| s07_territory | #7 | `/spike run s07_territory` | open ground; then hand-place furnaces/bots/blueprints | Cancel/refund viability |
| s08_registry | #8 | `/spike run s08_registry 5000 10` | open ground; then open machines, blueprint | gui.relative coverage, blueprint tags, dispatcher cost |
| s10_work | #10 | `/spike run s10_work` | on ore, next to trees | tree/ore/pollution/ghost API |
| s11_biters | #11 | `/spike run s11_biters 10 20 0` then `... 1` (flee) | open ground | Civilian vulnerability, evolution |
| s11_evolution_diag | #11 | `scripts/headless-spike.sh s11_evolution_diag` | anywhere (headless ok) | Pollution->evolution gates: map settings, pollutant type, immediate vs 600-tick readback, set_evolution_factor_by_pollution escape hatch; evidence for the inconclusive s11 result |
| s12_wildlife | #79 | `TICKS=1800 scripts/headless-spike.sh s12_wildlife` | flat | Docile game on its own force, commanded ranged hunt, `ev.cause` credit, wander |
| s13_science | #19 | `TICKS=1200 scripts/headless-spike.sh s13_science` | anywhere (headless ok) | Lab input whitelist, spoilage into `lab_trash`, staffing power control, tech progress |
| s01_units | #1 | `/spike run s01_units 300 60`, then `... 300 60 5` (biters); repeat with startup setting *colonist without attack_parameters* | forest | Colonist representation: go/no-go |
| s22_dome | #63 | `TICKS=1800 scripts/headless-spike.sh s22_dome` | headless, all four planets + a platform | Planet surfaces and properties, off-Gleba nil pollutant, `surface.platform` test, **gravity>=0.1 build gate inherited from chest clones blocks all colony buildings on platforms**, `allow_destroy_when_commands_fail=false`, no script-readable temperature |
| s23_dome_build | #63 | `TICKS=1800 scripts/headless-spike.sh s23_dome_build` | headless platform | Clearing `surface_conditions` on a prototype makes a 3x3/4x4 dome buildable on grown platform foundation; starter deck too small; scripted builds do not raise `on_space_platform_built_entity` |
| s24_dome_platform | #63 | `TICKS=1800 scripts/headless-spike.sh s24_dome_platform` | headless platform | A real Habitat Dome founds a colony on a platform: core alias, surface index, dome/house registries, scheduler chains, 64-tile territory, capacity 32, no forage, hall and townhouse still refused |
| m4_dome | #63 | `TICKS=6000 scripts/headless-spike.sh m4_dome` | Nauvis + Vulcanus/Fulgora | Dome-only founding, second emitter/house, core death promotion and dormancy, hostile-world hall refusal, ghost revive, foreign-force refusal, real evaluations |
| s17_gleba | #70 | `scripts/headless-spike.sh s17_gleba` | anywhere (headless ok) | Gleba spoil data (ticks, not seconds), perishable mod recipes, freshness inheritance vs `always_fresh`, cold restamp, spoil->spoilage/compost, spore ids |
| m2_gleba | #70 | `TICKS=19500 scripts/headless-spike.sh m2_gleba` | anywhere (headless ok) | Gleba Cuisine tech gate, Smokehouse cures fruit into jam, jam is house food / raw fruit is not |
| s21_gleba_spores | #70 | `scripts/headless-spike.sh s21_gleba_spores` | headless, Nauvis | Swamp/spore engine facts: `planet:create_surface()` association, 2-arg `pollute` adds 15 spores, 3-arg "spores" errors, `tree.destroy()` emits none, `is_spore` guards Nauvis |
| m4_swamp_fever | #70 | `scripts/headless-spike.sh m4_swamp_fever` | associated Gleba surface (headless ok) | Natural Swamp Fever catch on duty, Clinic cure, untreated death, seeded counters/desirability, and a real `scheduler → work.finish` smokehouse trip emitting 15 spores with a Nauvis zero control |
| m4_vulcanus_heat | #70 | `TICKS=1800 scripts/headless-spike.sh m4_vulcanus_heat` | headless, associated Vulcanus surface + Nauvis control | Nil `pollutant_type`, off-world pollution read as clean, dome-founded colony, natural Heat Stroke catch in the open, dome shelter, Clinic cure, untreated death, Nauvis zero control |
| s28_eva_hazards | #68 | `TICKS=1800 scripts/headless-spike.sh s28_eva_hazards` | headless platform | EVA/airlock hazards: prototype vs runtime ai_settings name, unit `allow_destroy_when_commands_fail` readback, entity weight probe, colonist collision mask layers, foundation-tile removal under a unit, chunk-gen calls, ghost revive on platform |
| s29_platform_command_fail | #4 | `TICKS=1800 scripts/headless-spike.sh s29_platform_command_fail` | headless platform | Runtime command-fail behavior on platform: impossible path observed with `allow_destroy_when_commands_fail` true vs false |
| m2_regression | #54 | `TICKS=12000 scripts/headless-spike.sh m2_regression` | headless, Nauvis | M2 release gate: produced-intermediate quota defaults/cap rule, water tower serves house with hall dry, tavern inspiration near/far, freight export reserve + demand seed, ledger stock signal on circuit wire |
| m4_release_regression | #71 | `TICKS=3600 scripts/headless-spike.sh m4_release_regression` | headless, Gleba + Vulcanus + Nauvis in one map | Release gate: Swamp Fever (natural catch/cure/death), Heat Stroke + Habitat Dome (dome founding/safe ring/cure/death + Nauvis control), Waystations (refuse/accept/grow/release), whistle death cleanup (real `on_entity_died` prune) |
| m3_regression | #62 | `TICKS=12000 scripts/headless-spike.sh m3_regression` | headless, Nauvis | M3 release gate: armory equip/restock/aura, militia scripted kill, garrison/watchtower guard + territory, patrol post autonomous nest clearing, waystation refuse/accept/release territory, command whistle lease and real death cleanup |
| m1_tech | #54 | `scripts/headless-spike.sh m1_tech` | anywhere (headless ok) | Colony tech graph integrity: reachability, lab coverage, vanilla interlocks, unconsumed packs |

Suggested order (fast→slow, riskiest first): s01, s02, s05, s09, s08, s07, s03, s04, s06, s10, s11.
UPS: save a map after spawning with `/spike run s01_units 300 600`, then `scripts/benchmark.sh <save> 3600` with/without the mod.
Headless (no player; no terrain-dependent spikes): `scripts/headless-spike.sh s05_pod s09_crates s04_platform s11_evolution_diag`.

## Not code-spikes
- #13 art: see `docs/ART.md`. #14 multiplayer/determinism: `scripts/lint-determinism.sh` + CI; MP test = host a LAN game, join from 2nd client, run `/spike run s08_registry`.
- Decisions (#16–#22) need your call, not a run.

## Caveats
Spike code was written without access to a Factorio install; API names follow 2.0 docs from memory. Expect a few [ERR]s from wrong signatures — fix in the spike, re-run, they're cheap.
