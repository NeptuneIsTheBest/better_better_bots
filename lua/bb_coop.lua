local BB = _G.BB

local CONSTANTS = BB.CONSTANTS
local THREAT_WEIGHTS = BB.THREAT_WEIGHTS
local CoopCacheManager = BB.CoopCacheManager
local Utils = BB.Utils
local UnitOps = BB.UnitOps
local ThreatAssessment = BB.ThreatAssessment
local CombatHelper = BB.CombatHelper
local AssignmentPlanner = BB.AssignmentPlanner

local clamp = Utils.clamp
local game_time = Utils.game_time
local get_unit_health_ratio = UnitOps.health_ratio
local are_units_foes = UnitOps.are_foes

local CoopSystem = {}

CoopSystem.data = BB.coop_data or {
    bot_observations = {},
    team_pressure_cache = {},
    assignment_snapshot = {},
    last_assignment_update = 0,
    assignment_dirty = true,
}
BB.coop_data = CoopSystem.data

CoopSystem.data.bot_observations = CoopSystem.data.bot_observations or {}
CoopSystem.data.team_pressure_cache = CoopSystem.data.team_pressure_cache or {}
CoopSystem.data.player_health = CoopSystem.data.player_health or {}
CoopSystem.data.assignment_snapshot = CoopSystem.data.assignment_snapshot or {}
if CoopSystem.data.assignment_dirty == nil then
    CoopSystem.data.assignment_dirty = true
end

local function _make_assignment_snapshot()
    return {
        by_bot = {},
        owners_by_target = {},
        target_load = {},
        effective_by_bot = {},
        effective_target_load = {},
    }
end

local function _clear_table(value)
    if type(value) ~= "table" then
        return {}
    end

    for key in pairs(value) do
        value[key] = nil
    end

    return value
end

local function _normalize_assignment_snapshot(snapshot)
    if type(snapshot) ~= "table" then
        snapshot = _make_assignment_snapshot()
    end

    snapshot.by_bot = type(snapshot.by_bot) == "table" and snapshot.by_bot or {}
    snapshot.owners_by_target = type(snapshot.owners_by_target) == "table"
            and snapshot.owners_by_target
            or {}
    snapshot.target_load = type(snapshot.target_load) == "table" and snapshot.target_load or {}
    snapshot.effective_by_bot = type(snapshot.effective_by_bot) == "table" and snapshot.effective_by_bot or {}
    snapshot.effective_target_load = type(snapshot.effective_target_load) == "table"
            and snapshot.effective_target_load or {}

    snapshot.generated_at = nil
    snapshot.age = nil
    snapshot.by_target = nil
    snapshot.candidate_counts = nil
    snapshot.dummy_assignments = nil
    snapshot.local_fallbacks = nil

    return snapshot
end

CoopSystem.data.priority_targets = nil
CoopSystem.data.teammates_status = nil
CoopSystem.data.optimal_assignments = nil
CoopSystem.data.assignment_debug = nil
CoopSystem.data.assignment_snapshot = _normalize_assignment_snapshot(
        CoopSystem.data.assignment_snapshot
)

local function _get_assignment_snapshot()
    local snapshot = CoopSystem.data.assignment_snapshot
    if type(snapshot) ~= "table"
            or type(snapshot.by_bot) ~= "table"
            or type(snapshot.owners_by_target) ~= "table"
            or type(snapshot.target_load) ~= "table"
            or type(snapshot.effective_by_bot) ~= "table"
            or type(snapshot.effective_target_load) ~= "table"
    then
        snapshot = _normalize_assignment_snapshot(snapshot)
        CoopSystem.data.assignment_snapshot = snapshot
    end

    return snapshot
end

local function _is_enabled()
    return Network:is_server() and BB:get("coop", false)
end

local function _get_ai_criminals()
    local group_ai = managers.groupai
    local group_state = group_ai and group_ai:state()

    return group_state
            and group_state.all_AI_criminals
            and group_state:all_AI_criminals()
            or {}
end

local function _get_char_criminals()
    local state = managers.groupai and managers.groupai:state()
    return state and state:all_char_criminals() or {}
end

local function _clear_reload_intent(data)
    if data then
        data._bb_reload_intent_t = nil
        data._bb_reload_intent_weapon = nil
        data._bb_reload_intent_seen = nil
    end
end

local function _get_teammate_status(bot_key, record, fresh)
    local unit = record and record.unit
    if not (alive(unit) and record.status ~= "removed" and record.status ~= "dead") then
        return nil
    end

    bot_key = tostring(bot_key)

    local cached = CoopCacheManager.teammate_status:get(bot_key)
    if not fresh and cached and cached.record == record and cached.unit == unit
            and cached.record_status == record.status
    then
        return cached
    end

    local combat_status = UnitOps.combat_status(unit)
    if not combat_status.is_alive or combat_status.is_dead then
        return nil
    end

    local damage = unit:character_damage()
    local health_entry = CoopSystem.data.player_health[bot_key]
    local health_ratio = damage and damage.health_ratio and damage:health_ratio()
            or health_entry and health_entry.unit == unit and health_entry.ratio
            or nil
    local unit_movement = unit:movement()
    local anim_data = unit:anim_data() or {}
    local is_ai = _get_ai_criminals()[unit:key()] == record
    local brain = is_ai and unit:brain()
    local logic_data = brain and brain._logic_data
    local internal = logic_data and logic_data.internal_data or {}
    local upper = is_ai and unit_movement and unit_movement:get_action(3)
    local reloading = anim_data.reload or upper and upper:type() == "reload" or false
    if not is_ai and managers.player and managers.player:player_unit() == unit then
        local state = unit_movement and unit_movement:current_state()
        reloading = state and state._is_reloading and state:_is_reloading() or reloading
    end
    local downed = combat_status.is_downed
            or unit_movement and unit_movement.need_revive and unit_movement:need_revive()
            or record.status == "disabled"
            or false
    local can_fight = record.status == nil and combat_status.can_fight and not downed
    local inventory = is_ai and unit:inventory()
    local weapon = inventory and inventory:equipped_unit()
    local weapon_base = alive(weapon) and weapon:base()
    local clip
    if weapon_base and weapon_base.ammo_info then
        local capacity
        capacity, clip = weapon_base:ammo_info()
    end
    local busy = internal.acting or internal.reviving or internal.exiting
            or anim_data.equip or anim_data.melee or anim_data.hurt
            or is_ai and unit_movement and unit_movement:chk_action_forbidden("action")
            or false
    if logic_data and logic_data._bb_reload_intent_t then
        if not can_fight or busy
                or logic_data._bb_reload_intent_weapon ~= weapon
                or game_time() >= logic_data._bb_reload_intent_t
                or logic_data._bb_reload_intent_seen and not reloading
        then
            _clear_reload_intent(logic_data)
        elseif reloading then
            logic_data._bb_reload_intent_seen = true
        end
    end
    local reserved = logic_data and logic_data._bb_reload_intent_t ~= nil or false
    reloading = reloading or reserved
    local can_fire = is_ai and can_fight and not reloading and not busy
            and type(clip) == "number" and clip > 0
            and unit_movement and not unit_movement:cool() or false

    if cached and cached.record == record and cached.unit == unit
            and cached.record_status == record.status
            and cached.logic_data == logic_data
            and cached.health_ratio == health_ratio and cached.is_downed == downed
            and cached.is_reloading == reloading and cached.can_fight == can_fight
            and cached.can_fire_now == can_fire
    then
        return cached
    end
    local status = {
        record = record,
        record_status = record.status,
        unit = unit,
        logic_data = logic_data,
        position = unit_movement and unit_movement:m_head_pos(),
        facing_direction = unit_movement and unit_movement:m_head_fwd(),
        health_ratio = health_ratio,
        in_danger = health_ratio ~= nil and health_ratio < CONSTANTS.LOW_HEALTH_RATIO,
        needs_cover = health_ratio ~= nil and health_ratio < 0.15,
        is_reloading = reloading,
        is_downed = downed,
        can_fight = can_fight,
        can_fire_now = can_fire,
    }

    CoopCacheManager.teammate_status:set(
            bot_key,
            status,
            CONSTANTS.COOP_STATUS_CACHE_TTL
    )

    return status
end

local function _get_teammate_status_for_unit(unit)
    if not alive(unit) then
        return nil
    end

    local u_key = unit:key()
    local record = _get_ai_criminals()[u_key]
    if record and record.unit == unit then
        return _get_teammate_status(u_key, record, true)
    end
end

function CoopSystem.reset_level_state()
    local data = CoopSystem.data

    data.bot_observations = _clear_table(data.bot_observations)
    data.team_pressure_cache = _clear_table(data.team_pressure_cache)
    data.player_health = _clear_table(data.player_health)
    for _, record in pairs(_get_ai_criminals()) do
        local brain = alive(record.unit) and record.unit:brain()
        local logic = brain and brain._logic_data
        _clear_reload_intent(logic)
        if logic then
            logic._bb_coop_reload_wait = nil
            logic._bb_coop_detection_requested_t = nil
        end
    end

    data.assignment_snapshot = _clear_table(data.assignment_snapshot)
    for key, value in pairs(_make_assignment_snapshot()) do
        data.assignment_snapshot[key] = value
    end

    data.last_assignment_update = -math.huge
    data.next_status_update = 0
    data.assignment_dirty = true

    CoopCacheManager.teammate_status:clear()
    CoopCacheManager.threat_value:clear()
    CoopCacheManager.suitability:clear()

    return true
end

local function _set_effective_target(assignment, bot_key, target_key)
    local previous = assignment.effective_by_bot[bot_key]
    if previous == target_key then
        return
    end

    local loads = assignment.effective_target_load
    if previous then
        local remaining = (loads[previous] or 1) - 1
        loads[previous] = remaining > 0 and remaining or nil
    end
    assignment.effective_by_bot[bot_key] = target_key
    if target_key then
        loads[target_key] = (loads[target_key] or 0) + 1
    end
end

local function _drop_bot_state(bot_key)
    bot_key = tostring(bot_key)
    local observation = CoopSystem.data.bot_observations[bot_key]
    if observation then
        _clear_reload_intent(observation.logic_data)
        if observation.logic_data then
            observation.logic_data._bb_coop_reload_wait = nil
        end
        for target_key in pairs(observation.targets) do
            CoopCacheManager.threat_value:clear(bot_key .. "_" .. target_key)
            CoopCacheManager.suitability:clear(bot_key .. "_" .. target_key)
        end
    end
    CoopSystem.data.bot_observations[bot_key] = nil
    CoopSystem.data.team_pressure_cache[bot_key] = nil
    CoopCacheManager.teammate_status:clear(bot_key)

    local snapshot = _get_assignment_snapshot()
    _set_effective_target(snapshot, bot_key, nil)
    local target_key = snapshot.by_bot[bot_key]
    if target_key then
        snapshot.by_bot[bot_key] = nil
        local owners = snapshot.owners_by_target[target_key]
        if owners then
            owners[bot_key] = nil
            local load = 0
            for _ in pairs(owners) do
                load = load + 1
            end

            if load == 0 then
                snapshot.owners_by_target[target_key] = nil
                snapshot.target_load[target_key] = nil
            else
                snapshot.target_load[target_key] = load
            end
        end
    end

    CoopSystem.data.assignment_dirty = true
end

local function _valid_observation(snapshot, observation, t)
    local data = snapshot.logic_data
    local detected = data and data.detected_attention_objects
    local attention = observation and observation.attention
    local raw_key = UnitOps.attention_key(attention)

    if not (detected and raw_key and rawequal(detected[raw_key], attention)) then
        return false
    end

    local unit = observation.unit
    if not alive(unit) or not alive(data.unit) then
        return false
    end

    if observation.resolved_reaction and attention.reaction ~= observation.raw_reaction then
        observation.resolved_reaction = nil
    end

    local damage = unit:character_damage()
    return not (damage and damage.dead and damage:dead())
            and not BB.IntimidationSystem.is_attack_protected(unit, t)
            and are_units_foes(data.unit, unit)
            and attention.unit == unit and attention.identified
            and t <= (observation.valid_until or 0)
            and CombatHelper.can_fire_at(data, attention, observation.resolved_reaction, t)
end

local function _remove_observed_target(snapshot, target_key)
    snapshot.targets[target_key] = nil
    if snapshot.fixed_target == target_key then
        snapshot.fixed_target = nil
    end
    local logic = snapshot.logic_data
    if logic and logic._last_target_u_key == target_key then
        logic._target_lock_until = nil
    end
end

local function _effective_target(snapshot, t, targets_validated)
    local data = snapshot.logic_data
    if not data or snapshot.objective ~= data.objective
            or t - snapshot.last_update > CONSTANTS.COOP_OBSERVATION_TTL
    then
        return nil
    end

    local attention = data.attention_obj
    local raw_key = UnitOps.attention_key(attention)
    local key = raw_key and tostring(raw_key)
    local target = key and snapshot.targets[key]
    if not target or not rawequal(attention, target.attention)
            or snapshot.restricted and snapshot.fixed_target ~= key
    then
        return nil
    end

    local movement = data.unit:movement()
    local aim = movement and movement._allow_fire == true and movement:attention()
    local upper = aim and aim.unit == target.unit and movement:get_action(3)
    if upper and upper:type() == "shoot"
            and (targets_validated or _valid_observation(snapshot, target, t))
    then
        return key
    end
end

local function _refresh_control_attack(observation)
    if not observation.check_control then
        return false
    end
    local brain = observation.unit.brain and observation.unit:brain()
    local internal = brain and brain._logic_data and brain._logic_data.internal_data
    local attacking = internal and (internal.tasing or internal.spooc_attack)
    local urgency = attacking and 3 or observation.base_urgency
    if observation.urgency == urgency then
        return false
    end
    observation.urgency = urgency
    return true
end

local function _cleanup_stale_observations(now, recheck_shields)
    local records = _get_ai_criminals()
    local invalidated = false
    local assignment = _get_assignment_snapshot()
    for bot_key, snapshot in pairs(CoopSystem.data.bot_observations) do
        local logic = snapshot.logic_data
        local unit = logic and logic.unit
        local record = alive(unit) and records[unit:key()]
        local status = record and record.unit == unit and _get_teammate_status(bot_key, record, true)
        local stale_snapshot = not (status and status.can_fight and snapshot.targets)
                or status.logic_data ~= logic
                or snapshot.objective ~= logic.objective
                or (now - (snapshot.last_update or 0)) > CONSTANTS.COOP_OBSERVATION_TTL

        if stale_snapshot then
            if status and status.can_fight then
                CoopSystem.request_detection_refresh(unit)
            end
            _drop_bot_state(bot_key)
            invalidated = true
        else
            if snapshot.can_fire_now ~= status.can_fire_now then
                snapshot.can_fire_now = status.can_fire_now
                CoopSystem.data.assignment_dirty = true
                invalidated = true
            end
            local check_shields = recheck_shields and (snapshot.last_update or 0) < now
            for target_key, observation in pairs(snapshot.targets) do
                local stale_target = not _valid_observation(snapshot, observation, now)
                if check_shields and not stale_target then
                    local attention = observation.attention
                    stale_target = CombatHelper.is_shield_blocked(
                            unit,
                            attention.m_head_pos or attention.verified_pos
                    )
                end

                if stale_target then
                    _remove_observed_target(snapshot, target_key)
                    CoopSystem.data.assignment_dirty = true
                    if assignment.by_bot[bot_key] == target_key
                            or assignment.effective_by_bot[bot_key] == target_key
                    then
                        invalidated = true
                        CoopSystem.request_detection_refresh(unit)
                    end
                elseif _refresh_control_attack(observation) then
                    invalidated = true
                    CoopCacheManager.threat_value:clear(bot_key .. "_" .. target_key)
                    if logic._last_target_u_key == target_key then
                        logic._target_lock_until = nil
                    end
                    CoopSystem.request_detection_refresh(unit)
                end
            end
            local effective = status.can_fire_now and _effective_target(snapshot, now, true) or nil
            _set_effective_target(assignment, bot_key, effective)
        end
    end
    return invalidated
end

function CoopSystem.is_teammate_combat_ready(unit)
    local status = _is_enabled() and _get_teammate_status_for_unit(unit)
    return status and status.can_fight or false
end

function CoopSystem.can_fire_now(unit, logic)
    local status = _is_enabled() and _get_teammate_status_for_unit(unit)
    return status and status.can_fire_now and (not logic or status.logic_data == logic) or false
end

function CoopSystem.request_detection_refresh(unit)
    local brain = alive(unit) and unit:brain()
    local data = brain and brain._logic_data
    local internal = data and data.internal_data
    local t = game_time()
    if internal and internal.detection_task_key
            and data._bb_coop_detection_requested_t ~= t
    then
        data._bb_coop_detection_requested_t = t
        managers.enemy:update_queue_task(internal.detection_task_key, nil, nil, t, nil, true)
    end
end

function CoopSystem.record_attention(data)
    if not (_is_enabled() and data and alive(data.unit)) then
        return
    end

    local bot_key = tostring(data.key or data.unit:key())
    local snapshot = CoopSystem.data.bot_observations[bot_key]
    if not snapshot or snapshot.logic_data ~= data then
        return
    end

    local ready = CoopSystem.can_fire_now(data.unit, data)
    if ready ~= snapshot.can_fire_now then
        CoopSystem.data.next_status_update = 0
    end
    local key = ready and _effective_target(snapshot, game_time()) or nil
    _set_effective_target(_get_assignment_snapshot(), bot_key, key)
end

function CoopSystem.get_reloading_teammates_count(exclude_key)
    if not _is_enabled() then
        return 0
    end

    local count = 0
    local exclude_key_str = exclude_key and tostring(exclude_key)
    for raw_key, record in pairs(_get_ai_criminals()) do
        local bot_key = tostring(raw_key)
        local status = _get_teammate_status(bot_key, record, true)

        if bot_key ~= exclude_key_str
                and status
                and status.can_fight
                and status.is_reloading
        then
            count = count + 1
        end
    end

    return count
end

function CoopSystem.begin_evaluation(unit, attention_objects)
    local evaluation = {
        head = UnitOps.head_pos(unit),
        teammates = {},
        covering = {},
        enemies = {},
    }
    local effective = _get_assignment_snapshot().effective_by_bot
    for key, record in pairs(_get_char_criminals()) do
        local status = _get_teammate_status(key, record)
        if status and status.position then
            evaluation.teammates[key] = status
            if status.unit ~= unit and status.can_fire_now and effective[tostring(key)]
                    and status.facing_direction
            then
                table.insert(evaluation.covering, status)
            end
        end
    end
    for _, attention in pairs(attention_objects or {}) do
        if attention.identified and attention.m_head_pos and alive(attention.unit)
                and are_units_foes(unit, attention.unit)
        then
            table.insert(evaluation.enemies, attention)
        end
    end
    return evaluation
end

local function _is_direction_covered(target_pos, evaluation)
    local my_pos = evaluation.head
    if not my_pos or #evaluation.covering == 0 or mvector3.distance_sq(target_pos, my_pos) < 0.01 then
        return false
    end

    local my_dir = target_pos - my_pos
    mvector3.normalize(my_dir)
    for _, status in ipairs(evaluation.covering) do
        local other_to_target = target_pos - status.position
        mvector3.normalize(other_to_target)
        if mvector3.dot(my_dir, other_to_target) > 0.6
                and mvector3.dot(status.facing_direction, other_to_target) > 0.6
        then
            return true
        end
    end

    return false
end

local function _role_changed(old_snapshot, restricted, fixed_target)
    if not old_snapshot then
        return restricted or fixed_target ~= nil
    end

    return old_snapshot.restricted ~= restricted
            or tostring(old_snapshot.fixed_target or "") ~= tostring(fixed_target or "")
end

local function _fixed_target(snapshot, t)
    if snapshot.restricted then
        return snapshot.fixed_target
    end

    local logic = snapshot.logic_data
    local locked = logic._last_target_u_key and tostring(logic._last_target_u_key)
    if locked and snapshot.targets[locked] and t < (logic._target_lock_until or 0) then
        for _, target in pairs(snapshot.targets) do
            if target.urgency >= 3 then
                return nil
            end
        end
        return locked
    end
end

local _update_assignments

function CoopSystem.submit_candidates(data, candidates, role)
    if not (_is_enabled() and data and alive(data.unit)) then
        return
    end

    local bot_key = tostring(data.key or data.unit:key())
    local status = _get_teammate_status_for_unit(data.unit)
    local old_snapshot = CoopSystem.data.bot_observations[bot_key]

    if not (status and status.can_fight) then
        if old_snapshot then
            _drop_bot_state(bot_key)
            _update_assignments(true)
        end
        return
    end

    local t = data.t or game_time()
    local restricted = role and role.restricted == true or false
    local fixed_target = role and role.target_key and tostring(role.target_key) or nil
    local observation_snapshot = {
        logic_data = data,
        objective = data.objective,
        last_update = t,
        targets = {},
        restricted = restricted,
        fixed_target = fixed_target,
        can_fire_now = status.can_fire_now,
    }
    local assignment = _get_assignment_snapshot()
    local previous_targets = old_snapshot and old_snapshot.targets
    local changed = not old_snapshot
    local force_replan = old_snapshot and (old_snapshot.can_fire_now ~= status.can_fire_now
            or old_snapshot.objective ~= data.objective or old_snapshot.logic_data ~= data)
    for target_key, candidate in pairs(candidates or {}) do
        target_key = tostring(target_key)
        if candidate.coop_assignable
                and candidate.data
                and alive(candidate.data.unit)
                and (candidate.valid_until or 0) >= t
        then
            local urgency = candidate.urgency or 1
            local previous = previous_targets and previous_targets[target_key]
            local same_unit = previous and previous.unit == candidate.data.unit
            local durable = candidate.durable == true
            if not same_unit or previous.urgency ~= urgency or previous.durable ~= durable then
                changed = true
                if urgency >= 3 or previous and previous.urgency >= 3
                        or previous and not same_unit
                then
                    force_replan = true
                    if data._last_target_u_key == target_key then
                        data._target_lock_until = nil
                    end
                end
            end
            observation_snapshot.targets[target_key] = {
                unit = candidate.data.unit,
                attention = candidate.data,
                resolved_reaction = candidate.reaction,
                raw_reaction = candidate.data.reaction,
                score = math.max(candidate.coop_score or 0, 0),
                urgency = urgency,
                base_urgency = candidate.base_urgency or 1,
                check_control = candidate.check_control,
                protecting = candidate.protecting,
                durable = durable,
                valid_until = candidate.valid_until,
            }
        end
    end

    if fixed_target and not observation_snapshot.targets[fixed_target] then
        fixed_target = nil
        observation_snapshot.fixed_target = nil
    end

    if previous_targets then
        for key, target in pairs(previous_targets) do
            if not observation_snapshot.targets[key] then
                changed = true
                if target.urgency >= 3 or assignment.by_bot[bot_key] == key
                        or assignment.effective_by_bot[bot_key] == key
                then
                    force_replan = true
                end
            end
        end
    end

    CoopSystem.data.bot_observations[bot_key] = observation_snapshot
    if force_replan or _role_changed(old_snapshot, restricted, fixed_target) then
        _update_assignments(true)
    elseif changed then
        CoopSystem.data.assignment_dirty = true
    end
end

_update_assignments = function(force, scheduled_t)
    local t = scheduled_t or game_time()
    if not _is_enabled() then
        return
    end

    force = _cleanup_stale_observations(t, scheduled_t ~= nil) or force
    if not force and (not CoopSystem.data.assignment_dirty
            or t - CoopSystem.data.last_assignment_update < CONSTANTS.ASSIGNMENT_UPDATE_INTERVAL)
    then
        return
    end

    CoopSystem.data.last_assignment_update = t
    CoopSystem.data.assignment_dirty = false

    local workers = {}
    local edges = {}
    local fixed_by_bot = {}
    local targets_by_key = {}
    local active_count = 0

    for bot_key, observation in pairs(CoopSystem.data.bot_observations) do
        if observation.can_fire_now and next(observation.targets) then
            local fixed_target = _fixed_target(observation, t)
            if fixed_target then
                fixed_by_bot[bot_key] = fixed_target
                active_count = active_count + 1
            elseif not observation.restricted then
                active_count = active_count + 1
                table.insert(workers, { key = bot_key })
                edges[bot_key] = observation.targets
                for target_key, edge in pairs(observation.targets) do
                    local target = targets_by_key[target_key]
                    if not target then
                        targets_by_key[target_key] = {
                            key = target_key,
                            urgency = edge.urgency,
                            max_score = edge.score,
                            durable = edge.durable,
                        }
                    else
                        target.urgency = math.max(target.urgency, edge.urgency)
                        target.max_score = math.max(target.max_score, edge.score)
                        target.durable = target.durable or edge.durable
                    end
                end
            end
        end
    end

    table.sort(workers, function(a, b)
        return tostring(a.key) < tostring(b.key)
    end)

    local targets = {}
    for _, target in pairs(targets_by_key) do
        target.focus = AssignmentPlanner.focus_for(target.urgency, target.durable, active_count)
        table.insert(targets, target)
    end

    local old_snapshot = _get_assignment_snapshot()
    local snapshot = AssignmentPlanner.solve({
        bots = workers,
        targets = targets,
        edges = edges,
        previous_by_bot = old_snapshot.effective_by_bot,
        fixed_by_bot = fixed_by_bot,
    })

    snapshot.active_count = active_count
    snapshot.effective_by_bot = old_snapshot.effective_by_bot
    snapshot.effective_target_load = old_snapshot.effective_target_load
    CoopSystem.data.assignment_snapshot = snapshot
    for bot_key, target_key in pairs(snapshot.by_bot) do
        if old_snapshot.by_bot[bot_key] ~= target_key
                and snapshot.effective_by_bot[bot_key] ~= target_key
        then
            CoopSystem.request_detection_refresh(CoopSystem.data.bot_observations[bot_key].logic_data.unit)
        end
    end
end

function CoopSystem.update(t)
    if not _is_enabled() or t < (CoopSystem.data.next_status_update or 0) then
        return
    end
    CoopSystem.data.next_status_update = t + CONSTANTS.ASSIGNMENT_UPDATE_INTERVAL
    if not next(CoopSystem.data.bot_observations) then
        return
    end
    if t - CoopSystem.data.last_assignment_update >= CONSTANTS.ASSIGNMENT_SCORE_REFRESH_INTERVAL then
        CoopSystem.data.assignment_dirty = true
    end
    _update_assignments(false, t)
end

function CoopSystem.get_assigned_target(my_key)
    local snapshot = _get_assignment_snapshot()
    return snapshot.by_bot[tostring(my_key)]
end

function CoopSystem.get_local_coverage(bot_key, t)
    local assignment = _get_assignment_snapshot()
    local coverage = { loads = {}, active_count = 0 }
    bot_key = tostring(bot_key)
    for key, snapshot in pairs(CoopSystem.data.bot_observations) do
        if snapshot.can_fire_now and next(snapshot.targets)
                and t - snapshot.last_update <= CONSTANTS.COOP_OBSERVATION_TTL
                and snapshot.objective == snapshot.logic_data.objective
                and (not snapshot.restricted or snapshot.fixed_target)
        then
            coverage.active_count = coverage.active_count + 1
            if key ~= bot_key then
                local target = _fixed_target(snapshot, t) or assignment.by_bot[key]
                        or assignment.effective_by_bot[key]
                if target and snapshot.targets[target] then
                    coverage.loads[target] = (coverage.loads[target] or 0) + 1
                end
            end
        end
    end
    return coverage
end

function CoopSystem.get_local_target_utility(bot_key, target_key, candidate, coverage)
    bot_key = tostring(bot_key)
    target_key = tostring(target_key)
    coverage = coverage or CoopSystem.get_local_coverage(bot_key, game_time())
    local urgency = candidate.urgency or 1
    local focus = AssignmentPlanner.focus_for(urgency, candidate.durable, coverage.active_count)
    return AssignmentPlanner.utility_for_load(
            candidate, target_key, coverage.loads[target_key], focus, _get_assignment_snapshot().effective_by_bot[bot_key]
    )
end

function CoopSystem.remove_target(target_u_key)
    if not Network:is_server() then
        return false
    end
    local target_key = tostring(target_u_key)
    local changed = false

    for bot_key, bot_snapshot in pairs(CoopSystem.data.bot_observations) do
        if bot_snapshot
                and bot_snapshot.targets
                and bot_snapshot.targets[target_key]
        then
            _remove_observed_target(bot_snapshot, target_key)
            CoopCacheManager.threat_value:clear(bot_key .. "_" .. target_key)
            CoopCacheManager.suitability:clear(bot_key .. "_" .. target_key)
            local logic = bot_snapshot.logic_data
            if logic and logic._last_target_u_key == target_key then
                CoopSystem.request_detection_refresh(logic.unit)
            end
            changed = true
        end
    end

    local snapshot = _get_assignment_snapshot()
    for bot_key, assigned_target in pairs(snapshot.by_bot) do
        if tostring(assigned_target) == target_key then
            snapshot.by_bot[bot_key] = nil
            changed = true
        end
    end

    if snapshot.owners_by_target[target_key] or snapshot.target_load[target_key] then
        changed = true
    end
    snapshot.owners_by_target[target_key] = nil
    snapshot.target_load[target_key] = nil
    for bot_key, key in pairs(snapshot.effective_by_bot) do
        if key == target_key then
            snapshot.effective_by_bot[bot_key] = nil
        end
    end
    snapshot.effective_target_load[target_key] = nil

    if changed then
        CoopSystem.data.assignment_dirty = true
        _update_assignments(true)
    end

    return changed
end

function CoopSystem.on_criminal_changed(unit)
    if not (Network:is_server() and unit) then
        return
    end
    local key = tostring(unit:key())
    _drop_bot_state(key)
    if not _get_char_criminals()[unit:key()] then
        CoopSystem.data.player_health[key] = nil
    end
    _clear_table(CoopSystem.data.team_pressure_cache)
    _update_assignments(true)
end

function CoopSystem.on_peer_left(peer_id)
    if not Network:is_server() then
        return
    end
    for key, entry in pairs(CoopSystem.data.player_health) do
        if entry.peer_id == peer_id then
            CoopSystem.data.player_health[key] = nil
            CoopCacheManager.teammate_status:clear(key)
        end
    end
    _clear_table(CoopSystem.data.team_pressure_cache)
end

function CoopSystem.on_player_health(unit, percent, peer)
    if not Network:is_server() or not alive(unit) or not peer or peer:unit() ~= unit
            or type(percent) ~= "number" or percent ~= percent
    then
        return
    end
    local key = tostring(unit:key())
    CoopSystem.data.player_health[key] = {
        unit = unit, ratio = clamp(percent / 100, 0, 1), peer_id = peer:id(),
    }
    CoopCacheManager.teammate_status:clear(key)
    _clear_table(CoopSystem.data.team_pressure_cache)
end

function CoopSystem.release_reload(data)
    _clear_reload_intent(data)
    CoopSystem.data.assignment_dirty = true
    if _is_enabled() then
        _update_assignments(true)
    end
end

local function _reload_cover_target(assignment, bot_key, status, t)
    local other = CoopSystem.data.bot_observations[bot_key]
    local key = status.can_fire_now and other and other.logic_data == status.logic_data
            and _effective_target(other, t) or nil
    if key then
        local attention = other.targets[key].attention
        if CombatHelper.is_shield_blocked(status.unit, attention.m_head_pos or attention.verified_pos) then
            _remove_observed_target(other, key)
            CoopSystem.request_detection_refresh(status.unit)
            _set_effective_target(assignment, bot_key, nil)
            return nil, nil, true
        end
    end
    _set_effective_target(assignment, bot_key, key)
    return key, key and other.targets[key].unit
end

function CoopSystem.reserve_reload(data, threats)
    if not _is_enabled() then
        return true
    end
    local t = game_time()
    data._bb_coop_reload_wait = nil
    local mine = CoopSystem.data.bot_observations[tostring(data.key or data.unit:key())]
    local my_pos = UnitOps.head_pos(data.unit)
    if not my_pos or not mine or mine.logic_data ~= data or mine.objective ~= data.objective
            or t - mine.last_update > CONSTANTS.COOP_OBSERVATION_TTL
    then
        data._bb_coop_reload_wait = "no_observation"
        return false
    end
    if not CoopSystem.can_fire_now(data.unit, data) then
        data._bb_coop_reload_wait = "not_ready"
        return false
    end

    threats = threats or CombatHelper.scan_reload_threats(data, true)
    local assignment = _get_assignment_snapshot()
    local covered = {}
    local reloads = 0
    local invalidated = false
    for key, record in pairs(_get_ai_criminals()) do
        local status = record.unit ~= data.unit and _get_teammate_status(key, record, true)
        if status and status.position and status.can_fight
                and mvector3.distance_sq(my_pos, status.position) <= CONSTANTS.COOP_SUPPORT_RANGE ^ 2
        then
            if status.is_reloading then
                reloads = reloads + 1
            end
            local target, unit, blocked = _reload_cover_target(assignment, tostring(key), status, t)
            invalidated = invalidated or blocked
            if target and threats.visible[target] == unit then
                covered[target] = true
            end
        end
    end

    local wait = not next(covered) and "no_cover" or nil
    for key, reason in pairs(threats.required_cover) do
        if not covered[key] then
            wait = reason
            if reason == "urgent_uncovered" then
                break
            end
        end
    end
    if reloads >= CONSTANTS.MAX_TACTICAL_RELOADING_TEAMMATES then
        wait = "teammate_reloading"
    end
    if wait then
        data._bb_coop_reload_wait = wait
        if invalidated then
            _update_assignments(true)
        end
        return false
    end

    data._bb_reload_intent_t = t + CONSTANTS.RELOAD_INTENT_TTL
    data._bb_reload_intent_weapon = data.unit:inventory():equipped_unit()
    data._bb_reload_intent_seen = nil
    _update_assignments(true)
    return true
end

local function _closest_teammate(pos, teammates)
    local closest, best_sq = nil, math.huge
    for _, status in pairs(teammates) do
        local dist_sq = mvector3.distance_sq(pos, status.position)
        if dist_sq < best_sq then
            closest, best_sq = status, dist_sq
        end
    end
    return closest, closest and math.sqrt(best_sq)
end

function CoopSystem.compute_dynamic_priority(my_unit, att_obj, data, target_pos, target_distance, context, evaluation)
    if not (alive(my_unit) and att_obj and att_obj.unit and alive(att_obj.unit)) then
        return 0, "normal"
    end

    local enemy = att_obj.unit
    local flags = context and context.flags or BB.classify_enemy(enemy, att_obj)
    local enemy_movement = enemy.movement and enemy:movement()
    local pos = target_pos
            or att_obj.m_head_pos
            or (enemy_movement
            and enemy_movement.m_head_pos
            and enemy_movement:m_head_pos())
    evaluation = evaluation or CoopSystem.begin_evaluation(my_unit, data.detected_attention_objects)
    local my_head = evaluation.head
    local dis = target_distance
            or att_obj.verified_dis
            or ((my_head and pos) and mvector3.distance(my_head, pos))
            or 2000

    local role_multiplier = ThreatAssessment.get_role_multiplier(
            enemy,
            att_obj,
            flags
    )
    local role_priority = math.max(role_multiplier - 1, 0)
            * THREAT_WEIGHTS.COOP_ROLE_SCALE
    if flags.shield then
        local blocked = context and context.shield_blocked
        if not context then
            blocked = CombatHelper.is_shield_blocked(my_unit, pos)
        end
        if blocked and dis > CONSTANTS.MELEE_DISTANCE then
            role_priority = role_priority * THREAT_WEIGHTS.COOP_SHIELD_BLOCKED_MUL
        end
    end

    local prio = role_priority
    local state = "normal"

    local enemy_brain = enemy.brain and enemy:brain()
    local attack = flags.tasing or flags.spooc_attack
    local victim_key = type(attack) == "table"
            and (UnitOps.attention_key(attack.target_u_data) or attack.target_u_key)
            or UnitOps.attention_key(CombatHelper.enemy_attention(enemy, enemy_brain, flags.turret))
    local victim = victim_key and evaluation.teammates[victim_key]
    local ally, ally_dist = victim, nil
    if pos then
        if victim then
            ally_dist = mvector3.distance(pos, victim.position)
        else
            ally, ally_dist = _closest_teammate(pos, evaluation.teammates)
        end
    end
    local ally_in_danger = ally and (ally.in_danger or ally.is_downed
            or ally.is_reloading or not ally.can_fight)
    local protecting = victim and ally_in_danger and CombatHelper.is_enemy_firing(enemy, enemy_brain) or false
    local team_factor = 1.0

    if ally_dist then
        local prox = clamp(1 - (ally_dist / CONSTANTS.COOP_TEAMMATE_DANGER_RANGE), 0, 1)
        team_factor = 1 + prox * 0.8 + (ally_in_danger and prox > 0 and 0.4 or 0)
        if prox > 0.5 then
            state = "near_teammate"
        end
    end

    if flags.dozer then
        if pos and my_head then
            local e_fwd = enemy_movement
                    and enemy_movement.m_head_fwd
                    and enemy_movement:m_head_fwd()
            if e_fwd then
                local to_me = my_head - pos
                mvector3.normalize(to_me)
                if mvector3.dot(e_fwd, to_me) > 0.7 then
                    prio = prio + THREAT_WEIGHTS.COOP_DOZER_FACING_BONUS
                    state = "dozer_facing"
                end
            end
        end
    end
    if flags.cloaker and dis < THREAT_WEIGHTS.COOP_CLOAKER_CLOSE_RANGE then
        prio = prio + THREAT_WEIGHTS.COOP_CLOAKER_CLOSE_BONUS
    end
    if flags.sniper and dis > THREAT_WEIGHTS.COOP_SNIPER_FAR_RANGE then
        prio = prio + THREAT_WEIGHTS.COOP_SNIPER_FAR_BONUS
    end

    if flags.tasing then
        prio = prio + THREAT_WEIGHTS.COOP_TASING_PRIO
        state = "tasing_teammate"
    end

    if flags.spooc_attack then
        prio = prio + THREAT_WEIGHTS.COOP_SPOOC_PRIO
        state = "spooc_attacking"
    end

    if pos then
        local cluster = 0
        for _, v in ipairs(evaluation.enemies) do
            if v ~= att_obj then
                local d = mvector3.distance_sq(pos, v.m_head_pos)
                if d <= CONSTANTS.CLUSTER_DISTANCE ^ 2 then
                    cluster = cluster + 1
                    if cluster >= 3 then
                        break
                    end
                end
            end
        end

        if cluster >= 3 then
            prio = prio + THREAT_WEIGHTS.COOP_CLUSTER_BONUS
        end
    end

    if pos and not _is_direction_covered(pos, evaluation) then
        prio = prio + (THREAT_WEIGHTS.DIRECTION_BONUS / 3)
    end

    if att_obj.verified then
        prio = prio + THREAT_WEIGHTS.COOP_VERIFIED_BONUS
    end

    prio = prio * ThreatAssessment.distance_falloff(dis, flags)

    prio = prio * team_factor
    return prio, state, protecting
end

function CoopSystem.calculate_team_pressure(unit, data)
    if not (alive(unit) and _is_enabled()) then
        return 0
    end

    local t = game_time()
    local u_key = tostring(unit:key())
    local cache = CoopSystem.data.team_pressure_cache[u_key]

    if cache and (t - cache.last_update) < 0.2 then
        return cache.pressure
    end

    local my_pos = unit:movement() and unit:movement():m_head_pos()
    if not my_pos then
        return 0
    end

    local pressure = 0

    for _, att_obj in pairs(data.detected_attention_objects or {}) do
        if att_obj.identified
                and att_obj.verified
                and att_obj.unit
                and alive(att_obj.unit)
                and are_units_foes(unit, att_obj.unit)
        then
            local dis = att_obj.verified_dis
            if dis and dis <= CONSTANTS.PRESSURE_SCAN_RANGE then
                pressure = pressure + CONSTANTS.PRESSURE_ENEMY_WEIGHT

                if dis < CONSTANTS.PRESSURE_CLOSE_ENEMY_DIST then
                    pressure = pressure + CONSTANTS.PRESSURE_ENEMY_WEIGHT
                end

                local flags = BB.classify_enemy(att_obj.unit, att_obj)
                if flags.special or flags.dozer or flags.taser or flags.cloaker then
                    pressure = pressure + CONSTANTS.PRESSURE_SPECIAL_WEIGHT
                end

                if flags.tasing or flags.spooc_attack then
                    pressure = pressure + CONSTANTS.TASING_PRESSURE_BONUS
                end
            end
        end
    end

    local my_key = tostring(unit:key())
    for raw_key, record in pairs(_get_char_criminals()) do
        local bot_key = tostring(raw_key)
        local status = _get_teammate_status(bot_key, record)
        if bot_key ~= my_key and status and status.position
                and mvector3.distance_sq(my_pos, status.position) <= CONSTANTS.COOP_SUPPORT_RANGE ^ 2
        then
            if status.is_downed then
                pressure = pressure + CONSTANTS.PRESSURE_DOWNED_WEIGHT
            elseif status.in_danger then
                pressure = pressure + CONSTANTS.PRESSURE_TEAMMATE_LOW_HEALTH_WEIGHT
            end

            if status.needs_cover and not status.is_downed then
                pressure = pressure + CONSTANTS.PRESSURE_TEAMMATE_LOW_HEALTH_WEIGHT * 0.5
            end

            if status.can_fight and status.is_reloading and not status.is_downed then
                pressure = pressure + CONSTANTS.PRESSURE_RELOADING_TEAMMATE_WEIGHT
            end
        end
    end

    local my_dmg = unit:character_damage()
    if my_dmg then
         local last_dmg_t = my_dmg.last_suppression_t and my_dmg:last_suppression_t()
         if last_dmg_t and (t - last_dmg_t) < CONSTANTS.RECENT_DAMAGE_DURATION then
             pressure = pressure + CONSTANTS.PRESSURE_RECENT_DAMAGE_WEIGHT
         end
    end

    local my_health = get_unit_health_ratio(unit)
    if my_health < CONSTANTS.MY_HEALTH_CRITICAL then
        pressure = pressure + CONSTANTS.MY_HEALTH_CRITICAL_PRESSURE
    elseif my_health < CONSTANTS.MY_HEALTH_LOW then
        pressure = pressure + CONSTANTS.MY_HEALTH_LOW_PRESSURE
    end

    pressure = clamp(pressure, 0, 1)
    CoopSystem.data.team_pressure_cache[u_key] = { pressure = pressure, last_update = t }
    return pressure
end

function CoopSystem.get_pressure_adjusted_reload_threshold(unit, data, base_threshold)
    if not _is_enabled() then
        return base_threshold
    end

    local pressure = CoopSystem.calculate_team_pressure(unit, data)

    local threshold = base_threshold

    if pressure >= CONSTANTS.PRESSURE_HIGH_THRESHOLD then
        local factor = (pressure - CONSTANTS.PRESSURE_HIGH_THRESHOLD) / (1 - CONSTANTS.PRESSURE_HIGH_THRESHOLD)
        threshold = math.lerp(base_threshold, CONSTANTS.PRESSURE_RELOAD_MIN, factor)
    elseif pressure <= CONSTANTS.PRESSURE_LOW_THRESHOLD then
        local factor = (CONSTANTS.PRESSURE_LOW_THRESHOLD - pressure) / CONSTANTS.PRESSURE_LOW_THRESHOLD
        threshold = math.lerp(base_threshold, CONSTANTS.PRESSURE_RELOAD_MAX, factor)
    end

    return clamp(threshold, 0, 1)
end

BB.CoopSystem = CoopSystem
