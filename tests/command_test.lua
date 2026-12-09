-- Command Whistle (#58): the pure rules. Engine facts live in s18_command; this file never mocks Factorio.
local command = require("scripts.model.command")

describe("command whistle (order precedence, #58)", function()
  it("refuses sleep, shelter, travel, commute, driving and children", function()
    for _, state in ipairs({"child", "to_bed", "sleeping", "to_shelter", "sheltered", "exposed",
        "to_platform", "waiting_train", "driving", "to_park", "visiting"}) do
      eq(command.commandable({state = state}), false, "should be protected: " .. state)
    end
    eq(command.commandable({state = "idle"}, {is_child = true}), false)
    eq(command.commandable({state = "idle"}, {is_truck = true}), false)
    eq(command.commandable({state = "idle"}, {is_commuter = true}), false)
    eq(command.commandable({state = "idle"}, {driving = true}), false)
    eq(command.commandable(nil, {alarm_covers = true}), true, "a colonist with no state is idle")
    eq(command.commandable({}, {}), true, "empty state table is treated as idle")
  end)

  it("orders idle and ordinary work trips, including guards and hunters", function()
    for _, state in ipairs({"idle", "to_construct", "building", "repairing", "to_pickup", "to_house",
        "to_hut", "to_machine", "to_crate", "to_pool", "to_tavern", "to_bin", "to_hall", "to_site",
        "working", "hunting", "to_tower", "guarding", "guarding-fight"}) do
      eq(command.commandable({state = state}), true, "should be orderable: " .. state)
    end
    eq(command.commandable({state = "unknown-future-state"}), false, "unknown states fail closed")
    eq(command.commandable({state = "commanded"}), true, "a new order can replace an existing lease")
  end)

  it("select sorts, dedupes and respects set/add/remove/clear", function()
    eq(table.concat(command.select({9, 2, 2, 5}, {7, 5, 1}, "set"), ","), "1,5,7")
    eq(table.concat(command.select({1, 5, 7}, {3, 5}, "add"), ","), "1,3,5,7")
    eq(table.concat(command.select({1, 3, 5, 7}, {3, 7}, "remove"), ","), "1,5")
    eq(table.concat(command.select({1, 5}, {9}, "clear"), ","), "")
    eq(table.concat(command.select({3, 1}, nil, "remove"), ","), "1,3")
    eq(table.concat(command.select(nil, {2, 1}, "add"), ","), "1,2")
    eq(table.concat(command.select(nil, {4, 2, 2}, "set"), ","), "2,4")
    eq(table.concat(command.select(nil, {1, 2}, "remove"), ","), "")
    eq(table.concat(command.select({}, {1, 2}, "remove"), ","), "")
    eq(table.concat(command.select({1}, {[2] = true, [3] = true}, "add"), ","), "1,2,3")
    eq(table.concat(command.select({1, 2, 3}, {[2] = true}, "remove"), ","), "1,3")
    eq(table.concat(command.select({[1] = true, [2] = true, [3] = true}, {2}, "remove"), ","), "1,3")
    eq(table.concat(command.select({1, 2, 3}, {{un = 2}}, "remove"), ","), "1,3")
    eq(table.concat(command.select(nil, {{un = 3}, {un = 1}}, "add"), ","), "1,3")
    eq(table.concat(command.select(nil, {{un = 2}, {un = 2}, {un = 1}}, "set"), ","), "1,2")
    eq(table.concat(command.select({1}, {2}, "bogus"), ","), "1,2")
    eq(table.concat(command.select({1, 2}, {}, "set"), ","), "")
    eq(table.concat(command.select({1, 2}, {}, "add"), ","), "1,2")
    eq(table.concat(command.select({1, 2}, {}, "remove"), ","), "1,2")
  end)

  it("to_list normalizes nil, map and array forms deterministically", function()
    eq(table.concat(command.to_list(nil), ","), "")
    eq(table.concat(command.to_list({}), ","), "")
    eq(table.concat(command.to_list({[3] = true, [1] = true}), ","), "1,3")
    eq(table.concat(command.to_list({5, 2, 2, 9}), ","), "2,5,9")
    eq(table.concat(command.to_list({{un = 7}, {un = 4}, {un = 7}}), ","), "4,7")
    eq(table.concat(command.to_list({[6] = {name = "no-un"}}), ","), "6")
    eq(table.concat(command.to_list({[5] = {un = "bad"}}), ","), "5")
    eq(table.concat(command.to_list({[5] = {un = 0}}), ","), "0")
    eq(table.concat(command.to_list({[4] = false, [2] = true}), ","), "2,4")
    eq(table.concat(command.to_list({1, {un = 2}, 3}), ","), "1,2,3")
    eq(table.concat(command.to_list({3, {un = 3}, 2, {un = 2}}), ","), "2,3")
    eq(table.concat(command.to_list({[1]=true, foo=true, [2]=false}), ","), "1,2")
    eq(table.concat(command.to_list({"bad", 2, "nope"}), ","), "2")
  end)

  it("accepts the storage map form and caps at MAX_SELECT without aliasing", function()
    local current = {[8] = true, [3] = true}
    local out = command.select(current, {[3] = true, [11] = true}, "add")
    eq(table.concat(out, ","), "3,8,11")
    current[5] = true
    eq(table.concat(out, ","), "3,8,11", "result must not alias its input")
    local many = {}
    for i = 1, command.MAX_SELECT + 50 do many[i] = true end
    local capped = command.select(nil, many, "set")
    eq(#capped, command.MAX_SELECT)
    eq(capped[1], 1)
    eq(capped[#capped], command.MAX_SELECT)
  end)

  it("abort intents describe every claim the adapter must release, without mutating", function()
    local st = {state = "to_pickup", job = "chop", colony_id = 4, carry = {{item = "wood", count = 3}},
      hut = {workers = {[7] = true}}, site_key = "tree:1,2", car = 88, trailer = 99}
    local intents = command.abort_intents(st)
    eq(intents.release_carry, true)
    eq(intents.free_hut_slot, true)
    eq(intents.free_site_claim, "tree:1,2")
    eq(intents.return_car, true)
    eq(intents.return_trailer, true)
    eq(intents.restore_destructible, false)
    eq(intents.release_gear_claim, false)
    eq(intents.release_patrol, false)
    eq(intents.old_job, "chop")
    eq(intents.old_state, "to_pickup")
    eq(st.state, "to_pickup", "input untouched")
    eq(st.site_key, "tree:1,2", "input untouched")
    local empty = command.abort_intents(nil)
    eq(empty.free_site_claim, false)
    eq(empty.old_job, "idle")
    eq(empty.release_carry, false)
    eq(empty.clear_carry_sprite, true)
    eq(empty.clear_label, true)
  end)

  it("guard and hunter intents free the hut post", function()
    for _, st in ipairs({{state = "guarding", job = "guard", hut = {}},
        {state = "hunting", job = "hunt", hut = {}}}) do
      eq(command.abort_intents(st).free_hut_slot, true)
      eq(command.commandable(st), true)
    end
  end)

  it("guarding-fight aborts like an orderable guard state", function()
    local intents = command.abort_intents({state = "guarding-fight", job = "guard", hut = {}})
    eq(intents.free_hut_slot, true)
    eq(intents.release_patrol, false)
    eq(command.commandable({state = "guarding-fight"}), true)
  end)

  it("guard travel state aborts without patrol or hut-slot side effects", function()
    local intents = command.abort_intents({state = "to_tower", job = "guard"})
    eq(intents.release_patrol, false)
    eq(intents.free_hut_slot, false)
    eq(intents.release_gear_claim, false)
  end)

  it("patrol intents flag route release", function()
    for _, state in ipairs({"patrolling", "patrol-engage"}) do
      local intents = command.abort_intents({state = state, job = "militia"})
      eq(intents.release_patrol, true, state)
      eq(intents.clear_label, true, state)
      eq(intents.clear_carry_sprite, true, state)
    end
    eq(command.abort_intents({state = "to_tower", job = "guard"}).release_patrol, false)
  end)

  it("abort intents carry gear data regardless of job", function()
    local gear = {weapon = "colony-bow", ammo_count = 2}
    local intents = command.abort_intents({state = "working", job = "mine", gear = gear})
    eq(intents.gear, gear)
    eq(intents.release_gear_claim, false)
  end)

  it("abort intents keep gear on patrol preemption but flag route release", function()
    local gear = {weapon = "colony-rifle"}
    local intents = command.abort_intents({state = "patrolling", job = "militia", gear = gear})
    eq(intents.gear, gear)
    eq(intents.release_patrol, true)
    eq(intents.release_gear_claim, true)
  end)

  it("abort intents release militia gear claim without patrol release off-route", function()
    local intents = command.abort_intents({state = "militia-hold", job = "militia"})
    eq(intents.release_gear_claim, true)
    eq(intents.release_patrol, false)
  end)

  it("abort intents release militia gear claim for militia travel state", function()
    local intents = command.abort_intents({state = "to_militia", job = "militia"})
    eq(intents.release_gear_claim, true)
    eq(intents.release_patrol, false)
    eq(intents.free_hut_slot, false)
  end)

  it("abort intents release militia gear claim during militia fight", function()
    local intents = command.abort_intents({state = "militia-fight", job = "militia"})
    eq(intents.release_gear_claim, true)
    eq(intents.release_patrol, false)
  end)

  it("abort intents never restores destructible for sheltered states", function()
    local intents = command.abort_intents({state = "sheltered", job = "haul"})
    eq(intents.restore_destructible, false)
  end)

  it("MOVE plans go_to_location with no distraction and a lease", function()
    local r = command.plan({12, 3}, command.ORDERS.MOVE, {position = {x = 5, y = -2}}, 1000,
      {colonies = {[12] = 2, [3] = 2}, jobs = {[12] = "haul", [3] = "chop"}, owner = 1})
    eq(table.concat(command.to_list(r.states), ","), "3,12")
    eq(r.states[12].state, "commanded")
    eq(r.states[12].job, "haul")
    eq(r.states[12].colony_id, 2)
    eq(r.states[12].lease_owner, 1)
    eq(r.states[12].until_tick, 1000 + command.LEASE_TICKS)
    eq(r.commands[12].kind, "go_to_location")
    eq(r.commands[12].destination.x, 5)
    eq(r.commands[12].destination.y, -2)
    eq(r.commands[12].radius, 1.5)
    eq(r.commands[12].distraction, "none")
  end)

  it("ATTACK_MOVE plans attack_area with by_enemy, ATTACK plans a target", function()
    local am = command.plan({4}, command.ORDERS.ATTACK_MOVE, {position = {x = 1, y = 2}, radius = 12}, 0)
    eq(am.commands[4].kind, "attack_area")
    eq(am.commands[4].radius, 12)
    eq(am.commands[4].distraction, "by_enemy")
    local am_default = command.plan({4}, command.ORDERS.ATTACK_MOVE, {position = {x = 1, y = 2}}, 0)
    eq(am_default.commands[4].radius, 8)
    local at = command.plan({4}, command.ORDERS.ATTACK, {position = {x = 1, y = 2}, enemy_un = 99}, 0)
    eq(at.commands[4].kind, "attack")
    eq(at.commands[4].target_un, 99)
    eq(at.commands[4].distraction, "none")
    eq(at.states[4].order, command.ORDERS.ATTACK)
  end)

  it("STOP issues a stop command but creates no lease", function()
    local r = command.plan({2, 1}, command.ORDERS.STOP, nil, 50)
    eq(next(r.states), nil)
    eq(r.commands[1].kind, "stop")
    eq(r.commands[1].ticks_to_wait, 0)
    eq(r.commands[1].distraction, "none")
    eq(r.commands[2].kind, "stop")
    eq(r.commands[2].ticks_to_wait, 0)
    eq(r.commands[2].distraction, "none")
  end)

  it("STOP accepts map-form selection", function()
    local r = command.plan({[3] = true, [1] = true}, command.ORDERS.STOP, nil, 50)
    eq(next(r.states), nil)
    eq(r.commands[1].kind, "stop")
    eq(r.commands[3].kind, "stop")
  end)

  it("STOP ignores lease context and still emits commands", function()
    local r = command.plan({5}, command.ORDERS.STOP, nil, 99,
      {colonies = {[5] = 2}, jobs = {[5] = "guard"}, owner = 7})
    eq(r.states[5], nil)
    eq(r.commands[5].kind, "stop")
    eq(r.commands[5].ticks_to_wait, 0)
    eq(r.commands[5].distraction, "none")
  end)

  it("plan stop with empty selection returns empty result", function()
    local r = command.plan({}, command.ORDERS.STOP, nil, 0)
    eq(next(r.states), nil)
    eq(next(r.commands), nil)
  end)

  it("command_for falls back to stop for unknown kinds", function()
    local cmd = command.command_for("not-an-order", {position = {x = 1, y = 2}})
    eq(cmd.kind, "stop")
    eq(cmd.ticks_to_wait, 0)
    eq(cmd.distraction, "none")
  end)

  it("plan treats unknown kind as stop with no commanded lease", function()
    local r = command.plan({7, 2}, "not-an-order", {position = {x = 9, y = 9}}, 50,
      {colonies = {[7] = 1}, jobs = {[7] = "guard"}, owner = 3})
    eq(next(r.states), nil)
    eq(r.commands[2].kind, "stop")
    eq(r.commands[2].ticks_to_wait, 0)
    eq(r.commands[2].distraction, "none")
    eq(r.commands[7].kind, "stop")
    eq(r.commands[7].ticks_to_wait, 0)
    eq(r.commands[7].distraction, "none")
  end)

  it("command_for accepts destination when position is absent", function()
    local cmd = command.command_for(command.ORDERS.MOVE, {destination = {x = 3, y = -4}})
    eq(cmd.kind, "go_to_location")
    eq(cmd.destination.x, 3)
    eq(cmd.destination.y, -4)
  end)

  it("command_for attack_move accepts destination fallback", function()
    local cmd = command.command_for(command.ORDERS.ATTACK_MOVE, {destination = {x = 9, y = -1}})
    eq(cmd.kind, "attack_area")
    eq(cmd.destination.x, 9)
    eq(cmd.destination.y, -1)
    eq(cmd.radius, 8)
  end)

  it("command_for attack_move defaults missing target to origin", function()
    local cmd = command.command_for(command.ORDERS.ATTACK_MOVE, nil)
    eq(cmd.kind, "attack_area")
    eq(cmd.destination.x, 0)
    eq(cmd.destination.y, 0)
    eq(cmd.radius, 8)
    eq(cmd.distraction, "by_enemy")
  end)

  it("command_for stop returns stop command regardless of target", function()
    local cmd = command.command_for(command.ORDERS.STOP, {position = {x = 9, y = 9}})
    eq(cmd.kind, "stop")
    eq(cmd.ticks_to_wait, 0)
    eq(cmd.distraction, "none")
  end)

  it("command_for defaults missing target to origin", function()
    local cmd = command.command_for(command.ORDERS.MOVE, nil)
    eq(cmd.kind, "go_to_location")
    eq(cmd.destination.x, 0)
    eq(cmd.destination.y, 0)
    eq(cmd.radius, 1.5)

    local empty = command.command_for(command.ORDERS.MOVE, {})
    eq(empty.destination.x, 0)
    eq(empty.destination.y, 0)
    eq(empty.radius, 1.5)
  end)

  it("command_for stop ignores target payload", function()
    local cmd = command.command_for(command.ORDERS.STOP, {position = {x = 9, y = 9}})
    eq(cmd.kind, "stop")
    eq(cmd.ticks_to_wait, 0)
    eq(cmd.distraction, "none")
  end)

  it("command_for defaults missing coordinate components to zero", function()
    local cmd = command.command_for(command.ORDERS.MOVE, {position = {x = 5}})
    eq(cmd.destination.x, 5)
    eq(cmd.destination.y, 0)
  end)

  it("command_for attack returns only attack fields", function()
    local cmd = command.command_for(command.ORDERS.ATTACK, {enemy_un = 9, position = {x = 1, y = 2}})
    eq(cmd.kind, "attack")
    eq(cmd.target_un, 9)
    eq(cmd.distraction, "none")
    eq(cmd.destination, nil)
    eq(cmd.radius, nil)
  end)

  it("command_for preserves explicit zero radius", function()
    local cmd = command.command_for(command.ORDERS.MOVE, {position = {x = 1, y = 2}, radius = 0})
    eq(cmd.kind, "go_to_location")
    eq(cmd.radius, 0)
  end)

  it("command_for preserves explicit zero radius for attack_move", function()
    local cmd = command.command_for(command.ORDERS.ATTACK_MOVE, {position = {x = 1, y = 2}, radius = 0})
    eq(cmd.kind, "attack_area")
    eq(cmd.radius, 0)
  end)

  it("plan preserves explicit zero radius in commands", function()
    local r = command.plan({1}, command.ORDERS.MOVE, {position = {x = 1, y = 2}, radius = 0}, 0)
    eq(r.commands[1].radius, 0)
    local am = command.plan({2}, command.ORDERS.ATTACK_MOVE, {position = {x = 1, y = 2}, radius = 0}, 0)
    eq(am.commands[2].radius, 0)
  end)

  it("command_for accepts destination field for move/attack-move", function()
    local move = command.command_for(command.ORDERS.MOVE, {destination = {x = 3, y = 4}})
    eq(move.destination.x, 3)
    eq(move.destination.y, 4)
    local am = command.command_for(command.ORDERS.ATTACK_MOVE, {destination = {x = 7, y = 8}})
    eq(am.destination.x, 7)
    eq(am.destination.y, 8)
  end)

  it("command_for prefers position over destination when both present", function()
    local cmd = command.command_for(command.ORDERS.MOVE, {position = {x = 1, y = 2}, destination = {x = 9, y = 9}})
    eq(cmd.destination.x, 1)
    eq(cmd.destination.y, 2)
  end)

  it("command_for defaults malformed destination coordinates to zero", function()
    local move = command.command_for(command.ORDERS.MOVE, {position = {x = 5}})
    eq(move.destination.x, 5)
    eq(move.destination.y, 0)
    local am = command.command_for(command.ORDERS.ATTACK_MOVE, {position = {y = 9}})
    eq(am.destination.x, 0)
    eq(am.destination.y, 9)
  end)

  it("command_for attack with nil target has no target_un", function()
    local cmd = command.command_for(command.ORDERS.ATTACK, nil)
    eq(cmd.kind, "attack")
    eq(cmd.target_un, nil)
    eq(cmd.distraction, "none")
  end)

  it("plan is deterministic and returns fresh tables", function()
    local a = command.plan({5, 2}, command.ORDERS.MOVE, {position = {x = 1, y = 1}}, 7)
    local b = command.plan({2, 5}, command.ORDERS.MOVE, {position = {x = 1, y = 1}}, 7)
    eq(table.concat(command.to_list(a.states), ","), table.concat(command.to_list(b.states), ","))
    eq(a.commands[2].destination.x, b.commands[2].destination.x)
    a.commands[2].destination.x = 99
    eq(b.commands[2].destination.x, 1, "plans must not share command tables")
  end)

  it("plan returns empty tables for nil selection", function()
    local r = command.plan(nil, command.ORDERS.MOVE, {position = {x = 0, y = 0}}, 10)
    eq(next(r.states), nil)
    eq(next(r.commands), nil)
  end)

  it("plan dedupes duplicate selection entries", function()
    local r = command.plan({5, 5, 2}, command.ORDERS.MOVE, {position = {x = 1, y = 1}}, 0)
    eq(table.concat(command.to_list(r.states), ","), "2,5")
    eq(r.commands[5].kind, "go_to_location")
    eq(r.commands[2].kind, "go_to_location")
  end)

  it("plan accepts map-form selection", function()
    local r = command.plan({[2] = true, [1] = true}, command.ORDERS.STOP, nil, 0)
    eq(next(r.states), nil)
    eq(r.commands[1].kind, "stop")
    eq(r.commands[2].kind, "stop")
  end)

  it("plan passes destination through for attack-move", function()
    local r = command.plan({4}, command.ORDERS.ATTACK_MOVE, {destination = {x = 5, y = 6}}, 0)
    eq(r.commands[4].kind, "attack_area")
    eq(r.commands[4].destination.x, 5)
    eq(r.commands[4].destination.y, 6)
    eq(r.commands[4].radius, 8)
  end)

  it("plan attack with nil target produces nil target_un", function()
    local r = command.plan({1}, command.ORDERS.ATTACK, nil, 0)
    eq(r.states[1].state, "commanded")
    eq(r.commands[1].kind, "attack")
    eq(r.commands[1].target_un, nil)
  end)

  it("plan attack_move with nil target defaults to origin", function()
    local r = command.plan({2}, command.ORDERS.ATTACK_MOVE, nil, 0)
    eq(r.states[2].state, "commanded")
    eq(r.commands[2].kind, "attack_area")
    eq(r.commands[2].destination.x, 0)
    eq(r.commands[2].destination.y, 0)
    eq(r.commands[2].radius, 8)
  end)

  it("plan defaults missing context to idle job with no colony or owner", function()
    local r = command.plan({7}, command.ORDERS.MOVE, {position = {x = 1, y = 2}}, 5)
    eq(r.states[7].job, "idle")
    eq(r.states[7].colony_id, nil)
    eq(r.states[7].lease_owner, nil)
    eq(r.states[7].until_tick, 5 + command.LEASE_TICKS)
  end)

  it("plan carries colony/job/owner context into lease state", function()
    local r = command.plan({5, 6}, command.ORDERS.MOVE, {position = {x = 1, y = 1}}, 10,
      {colonies = {[5] = 2}, jobs = {[5] = "militia", [6] = "haul"}, owner = 7})
    eq(r.states[5].colony_id, 2)
    eq(r.states[5].job, "militia")
    eq(r.states[5].lease_owner, 7)
    eq(r.states[5].order, command.ORDERS.MOVE)
    eq(r.states[6].colony_id, nil)
    eq(r.states[6].job, "haul")
    eq(r.states[6].lease_owner, 7)
  end)

  it("plan treats missing per-unit context keys as nil/default", function()
    local r = command.plan({1}, command.ORDERS.MOVE, {position = {x = 0, y = 0}}, 1,
      {colonies = {[2] = 9}, jobs = {[2] = "guard"}, owner = 5})
    eq(r.states[1].colony_id, nil)
    eq(r.states[1].job, "idle")
    eq(r.states[1].lease_owner, 5)
  end)

  it("plan carries attack context and lease fields", function()
    local r = command.plan({9}, command.ORDERS.ATTACK, {enemy_un = 77}, 10,
      {colonies = {[9] = 4}, jobs = {[9] = "militia"}, owner = 2})
    local st = r.states[9]
    eq(st.colony_id, 4)
    eq(st.job, "militia")
    eq(st.lease_owner, 2)
    eq(st.order, command.ORDERS.ATTACK)
    eq(st.until_tick, 10 + command.LEASE_TICKS)
    eq(r.commands[9].kind, "attack")
    eq(r.commands[9].target_un, 77)
  end)

  it("plan carries attack-move lease fields", function()
    local r = command.plan({3}, command.ORDERS.ATTACK_MOVE, {position = {x = 5, y = 6}, radius = 9}, 20,
      {colonies = {[3] = 1}, jobs = {[3] = "guard"}, owner = 8})
    local st = r.states[3]
    eq(st.colony_id, 1)
    eq(st.job, "guard")
    eq(st.lease_owner, 8)
    eq(st.order, command.ORDERS.ATTACK_MOVE)
    eq(st.until_tick, 20 + command.LEASE_TICKS)
    eq(r.commands[3].kind, "attack_area")
    eq(r.commands[3].radius, 9)
  end)

  it("plan does not mutate context tables", function()
    local colonies = {[1] = 10}
    local jobs = {[1] = "guard"}
    local ctx = {colonies = colonies, jobs = jobs, owner = 2}
    command.plan({1}, command.ORDERS.MOVE, {position = {x = 0, y = 0}}, 0, ctx)
    eq(colonies[1], 10)
    eq(jobs[1], "guard")
    eq(ctx.owner, 2)
  end)

  it("plan defaults missing target to origin move command", function()
    local r = command.plan({3}, command.ORDERS.MOVE, nil, 0)
    eq(r.states[3].state, "commanded")
    eq(r.commands[3].kind, "go_to_location")
    eq(r.commands[3].destination.x, 0)
    eq(r.commands[3].destination.y, 0)
    eq(r.commands[3].radius, 1.5)
  end)

  it("plan defaults missing attack_move target to origin", function()
    local r = command.plan({3}, command.ORDERS.ATTACK_MOVE, nil, 0)
    eq(r.states[3].order, command.ORDERS.ATTACK_MOVE)
    eq(r.commands[3].kind, "attack_area")
    eq(r.commands[3].destination.x, 0)
    eq(r.commands[3].destination.y, 0)
    eq(r.commands[3].radius, 8)
  end)

  it("plan defaults missing tick to zero", function()
    local r = command.plan({1}, command.ORDERS.MOVE, {position = {x = 1, y = 1}})
    eq(r.states[1].until_tick, command.LEASE_TICKS)
  end)

  it("plan accepts map-form selection", function()
    local r = command.plan({[5] = true, [2] = true}, command.ORDERS.MOVE, {position = {x = 1, y = 1}}, 10)
    eq(r.states[2].until_tick, 10 + command.LEASE_TICKS)
    eq(r.states[5].until_tick, 10 + command.LEASE_TICKS)
    eq(r.commands[2].destination.x, 1)
    eq(r.commands[5].destination.x, 1)
    eq(r.states[3], nil)
  end)

  it("plan dedupes duplicate selection ids", function()
    local r = command.plan({2, 2, 1, 2}, command.ORDERS.MOVE, {position = {x = 0, y = 0}}, 1)
    eq(r.states[1].until_tick, 1 + command.LEASE_TICKS)
    eq(r.states[2].until_tick, 1 + command.LEASE_TICKS)
    eq(r.commands[1].kind, "go_to_location")
    eq(r.commands[2].kind, "go_to_location")
    local n = 0
    for _ in pairs(r.states) do n = n + 1 end
    eq(n, 2)
  end)

  it("plan returns matching state and command keys", function()
    local r = command.plan({4, 2}, command.ORDERS.MOVE, {position = {x = 1, y = 2}}, 0)
    eq(r.states[2] ~= nil, true)
    eq(r.states[4] ~= nil, true)
    eq(r.commands[2] ~= nil, true)
    eq(r.commands[4] ~= nil, true)
    eq(r.states[3], nil)
    eq(r.commands[3], nil)
  end)

  it("expiry and completion release exactly when they should", function()
    local st = {state = "commanded", until_tick = 100}
    eq(command.expired(st, 99), false)
    eq(command.expired(st, 100), true)
    eq(command.expired(st, 150), true)
    eq(command.expired(st, "100"), false)
    eq(command.expired(st, nil), false)
    eq(command.after_completion(st, "success", 99), "release_to_work")
    eq(command.after_completion(st, "in_progress", 99), "keep")
    eq(command.after_completion(st, "in_progress", 100), "release_to_work")
    eq(command.after_completion(st, "in_progress", 150), "release_to_work")
    eq(command.after_completion(st, "in_progress", "99"), "keep")
    eq(command.after_completion(st, "deleted", 99), "release_to_work")
    eq(command.after_completion(st, "fail", 99), "release_to_work")
    eq(command.after_completion(st, "unknown", 99), "release_to_work")
    eq(command.after_completion(st, "in_progress", nil), "keep")
    eq(command.after_completion(st, "success", nil), "release_to_work")
    eq(command.after_completion(st, "deleted", nil), "release_to_work")
    eq(command.after_completion({state = "working"}, "success", 0), "keep")
    eq(command.expired({state = "working", until_tick = 0}, 999), false)
    eq(command.expired({state = "commanded"}, 0), true)
    eq(command.after_completion({state = "commanded"}, "in_progress", 0), "release_to_work")
    eq(command.after_completion(nil, "success", 0), "keep")
  end)

  it("is_commanded reports only the commanded lease state", function()
    eq(command.is_commanded({state = "commanded"}), true)
    eq(command.is_commanded({state = "idle"}), false)
    eq(command.is_commanded({state = "working"}), false)
    eq(command.is_commanded(nil), false)
    eq(command.is_commanded({}), false)
    eq(command.is_commanded("commanded"), false)
  end)

  it("is_colony_unit accepts only colonist and militia names", function()
    eq(command.is_colony_unit("colony-colonist"), true)
    eq(command.is_colony_unit("colony-militia"), true)
    eq(command.is_colony_unit("small-biter"), false)
    eq(command.is_colony_unit(nil), false)
    eq(command.is_colony_unit(""), false)
  end)

  it("disconnect cleanup drops one player's selection/markers and releases only their leases", function()
    local data = {selection = {[1] = {4, 7}, [2] = {9}},
      markers = {[1] = {"a"}, [2] = {"b"}}, owner = {[4] = 1, [7] = 1, [9] = 2}, leased = {[4]=true,[7]=true,[9]=true}, watchdog = true}
    local out = command.drop_player(data, 1)
    eq(out.selection[1], nil)
    eq(table.concat(out.selection[2], ","), "9")
    eq(out.markers[1], nil)
    eq(table.concat(out.markers_removed, ","), "a")
    eq(table.concat(out.released, ","), "4,7")
    eq(out.owner[9], 2)
    eq(out.leased[9], true)
    eq(out.leased[4], nil)
    eq(out.watchdog, true)
    eq(data.owner[4], 1, "input untouched")
    eq(command.drop_player(data, 3).released[1], nil)
  end)

  it("drop_player handles nil data", function()
    local out = command.drop_player(nil, 1)
    eq(next(out.selection), nil)
    eq(next(out.markers), nil)
    eq(next(out.owner), nil)
    eq(next(out.released), nil)
    eq(next(out.markers_removed), nil)
  end)

  it("drop_player releases owned leases when selection/markers are absent", function()
    local out = command.drop_player({owner = {[7] = 2, [3] = 1}}, 1)
    eq(table.concat(out.released, ","), "3")
    eq(out.owner[7], 2)
    eq(out.owner[3], nil)
    eq(next(out.selection), nil)
    eq(next(out.markers_removed), nil)
    eq(next(out.leased), nil)
  end)

  it("drop_player keeps all owners when none belong to the player", function()
    local out = command.drop_player({owner = {[7] = 2, [8] = 3}}, 1)
    eq(next(out.released), nil)
    eq(out.owner[7], 2)
    eq(out.owner[8], 3)
  end)

  it("drop_player returns released leases in sorted order", function()
    local out = command.drop_player({owner = {[10] = 1, [2] = 1, [7] = 2}}, 1)
    eq(table.concat(out.released, ","), "2,10")
    eq(out.owner[7], 2)
  end)

  it("drop_player removes only the player's markers when no leases or selection exist", function()
    local out = command.drop_player({markers = {[1] = {"m1"}, [2] = {"m2"}}}, 1)
    eq(table.concat(out.markers_removed, ","), "m1")
    eq(out.markers[1], nil)
    eq(table.concat(out.markers[2], ","), "m2")
    eq(next(out.released), nil)
  end)

  it("drop_player preserves other players' selections", function()
    local out = command.drop_player({selection = {[1] = {3, 5}, [2] = {4}}}, 1)
    eq(out.selection[1], nil)
    eq(table.concat(out.selection[2], ","), "4")
  end)

  it("drop_player does not mutate input tables", function()
    local data = {selection = {[1] = {7}, [2] = {8}}, markers = {[1] = {"m1"}, [2] = {"m2"}}, owner = {[7] = 1, [8] = 2}}
    local out = command.drop_player(data, 1)
    eq(table.concat(data.selection[1], ","), "7")
    eq(table.concat(data.selection[2], ","), "8")
    eq(table.concat(data.markers[1], ","), "m1")
    eq(data.owner[7], 1)
    eq(data.owner[8], 2)
    eq(out.selection == data.selection, false)
    eq(out.markers == data.markers, false)
    eq(out.owner == data.owner, false)
  end)

  it("labels are plain text and distinct for move vs attack", function()
    truthy(command.label_for(command.ORDERS.MOVE):find("moving", 1, true))
    truthy(command.label_for(command.ORDERS.ATTACK):find("attacking", 1, true))
    truthy(command.label_for(command.ORDERS.ATTACK_MOVE):find("attacking", 1, true))
    truthy(command.label_for(command.ORDERS.STOP):find("stopped", 1, true))
    truthy(command.label_for("unknown"):find("moving", 1, true))
    truthy(command.label_for(nil):find("moving", 1, true))
  end)
end)

-- Death cleanup (#58): a colonist killed under a whistle lease must not stay selected or leased. The pure
-- rules are here; the adapter's redraw is pinned in the mock test below and in s18_command's real engine case.
describe("command whistle death cleanup (#58)", function()
  it("forgets a dead unit in every player's selection and drops only that unit's lease/owner", function()
    local data = {selection = {[1] = {4, 7}, [2] = {7, 9}}, markers = {[1] = {"a"}, [2] = {"b"}},
      owner = {[4] = 1, [7] = 1, [9] = 2}, leased = {[4] = true, [7] = true, [9] = true}, watchdog = true}
    local out = command.forget_unit(data, 7)
    eq(table.concat(out.selection[1], ","), "4")
    eq(table.concat(out.selection[2], ","), "9")
    eq(table.concat(out.changed, ","), "1,2")
    eq(out.owner[7], nil)
    eq(out.leased[7], nil)
    eq(out.owner[4], 1)
    eq(out.owner[9], 2)
    eq(out.leased[4], true)
    eq(out.leased[9], true)
    eq(out.watchdog, true)
    eq(out.markers[1][1], "a", "marker render objects pass through untouched for the adapter")
    eq(data.selection[1][2], 7, "input untouched")
    eq(data.owner[7], 1, "input untouched")
  end)

  it("reports only the players who had the unit and accepts the map selection form", function()
    local data = {selection = {[3] = {[5] = true, [8] = true}, [4] = {[8] = true}}}
    local out = command.forget_unit(data, 5)
    eq(table.concat(out.selection[3], ","), "8")
    eq(table.concat(out.selection[4], ","), "8")
    eq(table.concat(out.changed, ","), "3")
    eq(command.forget_unit(data, 5).changed[2], nil)
  end)

  it("drops lease/owner even when the dead unit is in no player's selection", function()
    local data = {selection = {[1] = {4}}, owner = {[4] = 1, [7] = 2}, leased = {[4] = true, [7] = true}}
    local out = command.forget_unit(data, 7)
    eq(table.concat(out.selection[1], ","), "4")
    eq(next(out.changed), nil)
    eq(out.owner[7], nil)
    eq(out.leased[7], nil)
    eq(out.owner[4], 1)
    eq(out.leased[4], true)
  end)

  it("forget_unit reports changed players in sorted order", function()
    local out = command.forget_unit({selection = {[2] = {7}, [1] = {7, 8}}}, 7)
    eq(table.concat(out.changed, ","), "1,2")
    eq(table.concat(out.selection[1], ","), "8")
    eq(#out.selection[2], 0)
  end)

  it("forget_unit clears a leased-only entry with no owner or selection", function()
    local out = command.forget_unit({leased = {[9] = true}}, 9)
    eq(out.leased[9], nil)
    eq(next(out.selection), nil)
    eq(next(out.owner), nil)
    eq(next(out.changed), nil)
  end)

  it("forget_unit dedupes duplicate selection entries when removing a unit", function()
    local out = command.forget_unit({selection = {[1] = {5, 7, 7, 9}}}, 7)
    eq(table.concat(out.selection[1], ","), "5,9")
    eq(table.concat(out.changed, ","), "1")
  end)

  it("forget_unit empties a selection when the dead unit was the only entry", function()
    local out = command.forget_unit({selection = {[2] = {7}}}, 7)
    eq(#out.selection[2], 0)
    eq(table.concat(out.changed, ","), "2")
  end)

  it("forget_unit leaves unrelated players unchanged", function()
    local out = command.forget_unit({selection = {[1] = {5, 6}, [2] = {7}}, owner = {[7] = 2}, leased = {[7] = true}}, 7)
    eq(table.concat(out.selection[1], ","), "5,6")
    eq(#out.selection[2], 0)
    eq(table.concat(out.changed, ","), "2")
    eq(out.owner[7], nil)
    eq(out.leased[7], nil)
  end)

  it("forget_unit preserves watchdog and markers fields", function()
    local markers = {[1] = {"m"}}
    local out = command.forget_unit({markers = markers, watchdog = true, owner = {[9] = 1}, leased = {[9] = true}}, 9)
    eq(out.watchdog, true)
    eq(out.markers, markers)
    eq(out.owner[9], nil)
    eq(out.leased[9], nil)
  end)

  it("is a no-op for nil data and an absent unit number", function()
    eq(next(command.forget_unit(nil, 1).selection), nil)
    eq(next(command.forget_unit(nil, 1).owner), nil)
    local data = {selection = {[1] = {3}}, leased = {[3] = true}, owner = {[3] = 1}}
    local out = command.forget_unit(data, nil)
    eq(table.concat(out.selection[1], ","), "3")
    eq(out.leased[3], true)
    eq(out.owner[3], 1)
    eq(next(out.changed), nil)
  end)

  it("renumbers a selected and leased unit across players without losing ownership", function()
    local data = {selection = {[1] = {4, 7}, [2] = {[7] = true, [9] = true}},
      owner = {[7] = 2}, leased = {[7] = true, [9] = true}, watchdog = true, markers = {[1] = {"m"}}}
    local out = command.renumber(data, 7, 77)
    eq(table.concat(out.selection[1], ","), "4,77")
    eq(table.concat(out.selection[2], ","), "9,77")
    eq(table.concat(out.changed, ","), "1,2")
    eq(out.owner[7], nil)
    eq(out.owner[77], 2)
    eq(out.leased[7], nil)
    eq(out.leased[77], true)
    eq(out.leased[9], true)
    eq(out.watchdog, true)
    eq(out.markers[1][1], "m")
    eq(data.selection[1][2], 7, "input untouched")
  end)

  it("renumber is a no-op when the unit is absent or ids are invalid", function()
    local data = {selection = {[1] = {3}}, owner = {[3] = 1}, leased = {[3] = true}}
    local out = command.renumber(data, 9, 99)
    eq(table.concat(out.selection[1], ","), "3")
    eq(out.owner[3], 1)
    eq(out.leased[3], true)
    eq(next(out.changed), nil)
    local same = command.renumber(data, 3, 3)
    eq(same.owner[3], 1)
  end)
end)

-- Regression for the review's MAJOR finding: work.lua's hunt kill-credit (on_entity_died) writes meat into
-- st.carry whenever st.job == "hunt", even while state == "commanded". The old release_lease discarded the
-- whole state table, so the meat vanished. This pins the adapter's release path (the s18_command spike pins
-- the real hall insert). Reverting the fix (removing the work.release call) makes this test fail.
describe("command whistle release (item-loss regression, #58 review)", function()
  it("funnels a commanded hunter's carry through work.release before resetting the state", function()
    local mock = require("tests.mock_factorio")
    local env = mock.install(); env = env.reset()
    local released = {}
    package.loaded["scripts.work"] = {
      release = function(st)
        released[#released + 1] = {un = st.un, job = st.job, state = st.state, carry = st.carry}
        st.carry, st.state = nil, "idle"
      end,
      clear_label = function() end,
      assign = function() end,
      is_sleep_time = function() return false end,
    }
    package.loaded["scripts.scheduler"] = {register = function() end, after = function() end}
    local cmd = require("scripts.command")
    storage.unit_state, storage.unit_labels, storage.carry_sprites = {}, {}, {}
    storage.command = {selection = {}, markers = {}, owner = {}, leased = {}}
    storage.colonies = {[1] = {colonists = {[7] = {valid = true, name = "colony-colonist"}}}}
    storage.unit_state[7] = {un = 7, colony_id = 1, job = "hunt", state = "commanded",
      carry = {{item = "colony-meat", count = 3}}, until_tick = 9999}
    storage.command.leased[7] = true
    storage.command.owner[7] = 1
    cmd.release_lease(7, false)
    eq(#released, 1, "work.release must see the leased state")
    eq(released[1].job, "hunt")
    eq(released[1].state, "commanded")
    eq(released[1].carry[1].item, "colony-meat")
    eq(released[1].carry[1].count, 3)
    eq(storage.unit_state[7].state, "idle")
    eq(storage.unit_state[7].carry, nil)
    eq(storage.command.leased[7], nil)
    eq(storage.command.owner[7], nil)
  end)
end)

describe("command whistle death cleanup adapter (#58)", function()
  it("prunes a dead unit from every selection, redraws only affected players and drops its lease", function()
    local mock = require("tests.mock_factorio")
    local env = mock.install(); env = env.reset()
    package.loaded["scripts.work"] = {release = function() end, clear_label = function() end,
      assign = function() end, is_sleep_time = function() return false end}
    package.loaded["scripts.scheduler"] = {register = function() end, after = function() end}
    local cmd = require("scripts.command")
    local destroyed = 0
    local function mark() return {valid = true, destroy = function() destroyed = destroyed + 1 end} end
    storage.command = {selection = {[1] = {7, 9}, [2] = {7}},
      markers = {[1] = {mark()}, [2] = {mark()}},
      owner = {[7] = 1, [9] = 2}, leased = {[7] = true, [9] = true}}
    storage.unit_state = {[7] = {colony_id = 1}, [9] = {colony_id = 1}}
    storage.colonies = {[1] = {colonists = {[7] = {valid = true, surface = {}},
      [9] = {valid = true, surface = {}}}}}
    cmd.died(7)
    eq(table.concat(storage.command.selection[1], ","), "9")
    eq(table.concat(storage.command.selection[2], ","), "")
    eq(storage.command.owner[7], nil)
    eq(storage.command.leased[7], nil)
    eq(storage.command.owner[9], 2)
    eq(storage.command.leased[9], true)
    eq(destroyed, 2, "both players had their old circles cleared")
    eq(#storage.command.markers[1], 1, "player 1's surviving unit is redrawn")
    eq(#storage.command.markers[2], 0, "player 2 keeps an empty selection")
  end)
end)

-- Re-review regression: construct.finish used to guard only on st.job == "construct". A lease preserves the
-- job, so a 30-tick timer scheduled before the order fired on the commanded state and reassigned the colonist.
describe("construct.finish vs a live lease (#58 re-review)", function()
  it("a stale 30-tick build timer cannot overwrite a commanded state", function()
    local mock = require("tests.mock_factorio")
    local env = mock.install(); env = env.reset()
    local handlers = {}
    package.loaded["scripts.scheduler"] = {
      register = function(name, fn) handlers[name] = fn end,
      after = function() end, at = function() end,
    }
    require("scripts.work")
    storage.colonies, storage.unit_state = {}, {}
    -- A live-looking colony so an unguarded handler actually reaches its `state = "idle"` write.
    storage.colonies[1] = {hall = {valid = true}, colonists = {[7] = {valid = true}}, claimed = {}}
    storage.unit_state[7] = {colony_id = 1, job = "construct", state = "commanded", until_tick = 9999}
    local finish = handlers["construct.finish"]
    truthy(finish, "construct.finish registered")
    -- pcall keeps a mock-only error from masking the state assertion: the unguarded handler writes idle
    -- before it reaches work's colony_mod calls, so the assertion below is the real mutation guard.
    pcall(finish, {un = 7})
    eq(storage.unit_state[7].state, "commanded", "stale timer must not end the lease")
    eq(storage.unit_state[7].job, "construct")
    eq(storage.unit_state[7].until_tick, 9999, "lease must remain live")
  end)
end)
