local BB = _G.BB

local CONSTANTS = BB.CONSTANTS
local CombatHelper = BB.CombatHelper
local UnitOps = BB.UnitOps
local Utils = BB.Utils

local game_time = Utils.game_time

local CoverTactics = BB.CoverTactics or {}
BB.CoverTactics = CoverTactics

local tmp_target_pos = Vector3()
local tmp_fire_from = Vector3()

local function _is_live_player(unit)
    if not alive(unit) then
        return false
    end

    local group_ai = managers.groupai
    local group_state = group_ai and group_ai:state()
    local players = group_state and group_state:all_player_criminals()
    local record = players and players[unit:key()]

    return record and record.status ~= "dead" or false
end

local function _is_ordinary_player_follow(objective)
    return objective
            and objective.type == "follow"
            and objective.attitude == nil
            and not objective.forced
            and _is_live_player(objective.follow_unit)
end

local function _is_player_follow(objective)
    return objective
            and objective.type == "follow"
            and _is_live_player(objective.follow_unit)
end

local function _objective_blocks_movement(objective)
    return objective
            and (objective.forced
            or objective._bb_hold_return
            or objective._bb_hold_stationary
            or objective._bb_rescue_cloaker_key
            or objective._bb_proactive_phase == "advance"
            or objective.type == "follow" and objective.called
                    and not objective.in_place and not objective._bb_rescue_guard
            or objective.type == "revive"
            or objective.type == "act"
            or objective.type == "throw_bag")
end

local function _is_combat_attention(attention, reaction)
    reaction = reaction or attention and attention.reaction
    if not attention or type(reaction) ~= "number"
            or reaction < AIAttentionObject.REACT_COMBAT
            or not alive(attention.unit)
    then
        return false
    end

    local damage = attention.unit:character_damage()
    local dead = damage and damage.dead
    return not (dead == true or type(dead) == "function" and damage:dead())
end

local function _is_current_assault(data, my_data)
    return data
            and data.name == "assault"
            and my_data
            and data.internal_data == my_data
            and not my_data.exiting
end

local function _new_state(data, t)
    local parity_key = type(data.pos_rsrv_id) == "number"
            and data.pos_rsrv_id
            or data.key

    return {
        phase = "clear",
        lane = "-",
        next_lane_check_t = t,
        next_reposition_t = t,
        force_cover = false,
        return_retries = 0,
        failed_covers = {},
        searches = {},
        reposition_sign = type(parity_key) == "number"
                and (parity_key % 2 == 0 and 1 or -1)
                or 1,
    }
end

local function _cover_matches(a, b)
    return a ~= nil
            and b ~= nil
            and (a == b
            or type(a) == "table"
            and type(b) == "table"
            and a[1] == b[1])
end

local function _reloading(data, movement)
    local upper = movement:get_action(3)
    return data.unit:anim_data().reload or upper and upper:type() == "reload"
end

local function _danger_reason(data, movement, t, native_wants)
    if data.is_suppressed then
        return "suppressed"
    end

    if _reloading(data, movement) then
        return "reload"
    end

    local damage = data.unit:character_damage()
    local last_hit = damage and damage.last_suppression_t and damage:last_suppression_t()
    if type(last_hit) == "number" and t < last_hit + CONSTANTS.COVER_TACTICS_RECENT_HIT then
        return "hit"
    end

    if native_wants and not data.internal_data.moving_to_cover then
        return "low_ammo"
    end
end

local function _remembered_position(attention, t)
    if type(attention.verified_t) == "number"
            and t < attention.verified_t + CONSTANTS.COVER_TACTICS_TARGET_MEMORY
    then
        return attention.last_verified_pos or attention.verified_pos
    end
end

local function _get_target_position(attention, t)
    if not attention.verified then
        return _remembered_position(attention, t)
    end

    local target = attention.unit
    if BB:get("combat", false) then
        local head = UnitOps.head_pos(target)
        if head then
            return head
        end
    end

    local handler = attention.handler
    if handler and handler.get_attention_m_pos then
        local pos = handler:get_attention_m_pos()
        if pos then
            return pos
        end
    end

    local damage = target:character_damage()
    if damage and damage.shoot_pos_mid then
        damage:shoot_pos_mid(tmp_target_pos)
        return tmp_target_pos
    end
    return attention.m_head_pos or attention.verified_pos or attention.last_verified_pos
end

local function _fire_lane_is_clear(data, attention, from_pos, target_pos, direct)
    local slotmask, ignore_units = CombatHelper.fire_lane_slotmask(data.unit)
    if not (slotmask and from_pos and target_pos) then
        return false
    end

    local ray = World:raycast(
            "ray", from_pos, target_pos,
            "slot_mask", slotmask, "ignore_unit", ignore_units
    )
    if not ray or ray.unit == attention.unit then
        return true
    end

    return not direct and alive(ray.unit) and UnitOps.are_foes(data.unit, ray.unit) or false
end

local function _record_search(state, attention, t)
    for key, verified_t in pairs(state.searches) do
        if t >= verified_t + CONSTANTS.COVER_TACTICS_TARGET_MEMORY then
            state.searches[key] = nil
        end
    end
    state.searches[state.target_key] = attention.verified_t
end

local function _update_lane(data, state, movement, attention, t, force)
    local key = UnitOps.attention_key(attention)
    local verified = attention and attention.verified == true or false
    local changed = key ~= state.target_key
    if changed or verified ~= state.verified then
        state.blocked_since_t = nil
        state.next_lane_check_t = t
        state.verified = verified
        state.target_key = key
        if changed and state.phase ~= "returning" then
            state.next_reposition_t = t
        end
        if key and (verified or state.searches[key] ~= attention.verified_t) then
            state.searches[key] = nil
        end
    end

    if not force and t < state.next_lane_check_t then
        return nil, changed
    end
    state.next_lane_check_t = t + CONSTANTS.COVER_TACTICS_LANE_CHECK_INTERVAL

    local pos = attention and _get_target_position(attention, t)
    local lane = "-"
    if pos then
        if verified then
            lane = _fire_lane_is_clear(data, attention, movement:m_head_pos(), pos)
                    and "clear" or "blocked"
        else
            lane = "lost"
            if not changed and not state.searches[key]
                    and (state.phase == "peeking" or state.phase == "exposed") then
                _record_search(state, attention, t)
            end
        end
    end

    if state.lane ~= lane then
        local previous = state.lane
        state.lane = lane
        if previous == "blocked" or lane == "blocked" or previous == "lost" or lane == "lost" then
            BB.CoopSystem.request_detection_refresh(data.unit)
        end
    end

    local my_data = data.internal_data
    if lane == "blocked" and (movement._allow_fire or my_data.firing) then
        my_data.firing = true
        CopLogicAttack.aim_allow_fire(false, movement:attention() ~= nil, data, my_data)
    end
    return pos, changed
end

local function _movement_is_hard_blocked(data, my_data, movement)
    return _objective_blocks_movement(data.objective)
            or movement:should_stay()
            or movement:carrying_bag()
            or my_data.surprised
            or my_data.reviving
            or my_data._turning_to_intimidate
end

local function _can_start_movement(my_data, movement)
    local lower = movement:get_action(2)
    if movement:chk_action_forbidden("walk") or lower and lower:type() == "walk"
            or my_data.turning
            or my_data.has_old_action
            or my_data.acting
            or my_data.advancing
            or my_data.moving_to_cover
            or my_data.walking_to_cover_shoot_pos
            or my_data.charge_path_search_id
    then
        return false
    end

    return true
end

function CoverTactics:search_tracking_position(data, attention, reaction, t)
    local my_data = data and data.internal_data
    local state = my_data and my_data._bb_cover_tactics
    if not state or not _is_current_assault(data, my_data) or my_data.attitude ~= "engage"
            or not attention or attention ~= data.attention_obj or attention.verified or attention.nearly_visible
            or not _is_combat_attention(attention, reaction) or state.suspended or state.danger
    then
        return nil
    end

    local movement = alive(data.unit) and data.unit:movement()
    if not movement or _movement_is_hard_blocked(data, my_data, movement)
            or _danger_reason(data, movement, t, my_data.want_to_take_cover) then
        return nil
    end

    local key = UnitOps.attention_key(attention)
    local same_target = state.target_key == key
    if state.phase == "peeking" or state.phase == "exposed" then
        if state.searching and same_target and state.searches[key] == attention.verified_t
                and (state.phase == "peeking" or t < state.expose_until_t) then
            return _remembered_position(attention, t)
        end
        return nil
    end

    if state.phase == "returning" or state.phase == "repositioning"
            or not my_data.in_cover or state.searches[key] == attention.verified_t
            or not _can_start_movement(my_data, movement) then
        return nil
    end

    local since = same_target and state.lane == "lost" and state.blocked_since_t or t
    local earliest = math.max(t, since + CONSTANTS.COVER_TACTICS_BLOCKED_TIMEOUT,
            same_target and state.next_reposition_t or t)
    return _remembered_position(attention, earliest)
end

local function _refresh_search_target(data, state)
    local waiting = state.phase == "blocked" and state.lane == "lost" and state.blocked_since_t
    local attention = data.attention_obj
    if (state.searching or waiting) and attention and not attention.verified and not attention.nearly_visible
            and BB:get("coop", false) then
        BB.CoopSystem.request_detection_refresh(data.unit)
    end
end

local function _follow_anchor(data)
    local objective = data.objective
    local follow_unit = objective and objective.follow_unit
    if objective
            and objective._bb_rescue_guard
            and alive(follow_unit)
    then
        local movement = follow_unit:movement()
        if movement then
            return movement:m_newest_pos(),
                    movement:nav_tracker(),
                    CONSTANTS.RESCUE_GUARD_POSITION_RANGE,
                    true
        end
    elseif _is_player_follow(objective) then
        local movement = follow_unit:movement()
        if movement then
            return movement:m_newest_pos(),
                    movement:nav_tracker(),
                    CONSTANTS.COVER_TACTICS_FOLLOW_MAX_DISTANCE,
                    true
        end
    end

    local movement = data.unit:movement()
    return data.m_pos,
            movement and movement:nav_tracker(),
            CONSTANTS.COVER_TACTICS_FOLLOW_MAX_DISTANCE,
            false
end

local function _position_available(data, pos, anchor, radius)
    return pos and anchor and mvector3.distance_sq(pos, anchor) <= radius * radius
            and managers.navigation:is_pos_free({
                position = pos,
                radius = CONSTANTS.COVER_TACTICS_RESERVATION_RADIUS,
                filter = data.pos_rsrv_id,
            })
end

local function _tracker_valid(tracker)
    return alive(tracker) and not tracker:lost()
end

local function _cover_available(data, cover, anchor, radius)
    local raw = type(cover) == "table" and cover[1]
    if not (type(raw) == "table" and raw[1] and raw[2] and _tracker_valid(raw[3])) then
        return false
    end

    local segments = managers.navigation._nav_segments
    local segment = segments and segments[raw[3]:nav_segment()]
    if segments and (not segment or segment.disabled) then
        return false
    end
    return _position_available(data, raw[1], anchor, radius)
            and (not cover[5] or _position_available(data, cover[5], anchor, radius))
end

local function _remember_failure(state, cover, t)
    if not (cover and cover[1] and state.target_key) then
        return
    end
    for key, failures in pairs(state.failed_covers) do
        for raw, until_t in pairs(failures) do
            if t >= until_t then
                failures[raw] = nil
            end
        end
        if not next(failures) then
            state.failed_covers[key] = nil
        end
    end
    local failures = state.failed_covers[state.target_key] or {}
    failures[cover[1]] = t + CONSTANTS.COVER_TACTICS_FAILED_COVER_COOLDOWN
    state.failed_covers[state.target_key] = failures
end

local function _recently_failed(state, cover, t)
    local failures = state.failed_covers[state.target_key]
    return failures and t < (failures[cover[1]] or 0)
end

local function _threat_position(attention, target_pos)
    local tracker = attention.verified and attention.nav_tracker
    if _tracker_valid(tracker) then
        return tracker:field_position() or target_pos
    end
    return target_pos
end

local function _facing_threat(cover, anchor, follow, threat_pos)
    if follow then
        return CopLogicAttack._verify_follow_cover(cover[1], anchor, threat_pos, 200, nil)
    end
    return CopLogicAttack._verify_cover(cover[1], threat_pos)
end

local function _destination_valid(data, cover)
    local anchor, _, radius, follow = _follow_anchor(data)
    if not _cover_available(data, cover, anchor, radius) then
        return false
    end
    local attention = data.attention_obj
    if _is_combat_attention(attention) and attention.verified then
        local threat = _threat_position(attention, attention.m_pos or attention.verified_pos)
        if threat then
            return _facing_threat(cover, anchor, follow, threat)
        end
    end
    return true
end

local function _shot_from_position(data, attention, pos, height, target_pos)
    mvector3.set(tmp_fire_from, pos)
    mvector3.set_z(tmp_fire_from, pos.z + height)
    return _fire_lane_is_clear(data, attention, tmp_fire_from, target_pos, true)
end

local function _firing_height(data)
    local allowed = data.char_tweak and data.char_tweak.allowed_poses
    if data.objective and data.objective.pose == "crouch" or allowed and not allowed.stand then
        return 80
    end
    return 150
end

local function _has_reposition_shot(data, attention, target_pos, cover_pos, offset, path_end)
    local height = _firing_height(data)
    if offset and mvector3.distance_sq(offset, cover_pos) > 0
            and not _shot_from_position(data, attention, offset, height, target_pos) then
        return false
    end
    if not _shot_from_position(data, attention, cover_pos, height, target_pos) then
        return false
    end
    if path_end and mvector3.distance_sq(path_end, cover_pos) > 0
            and (not offset or mvector3.distance_sq(path_end, offset) > 0) then
        return _shot_from_position(data, attention, path_end, height, target_pos)
    end
    return true
end

local function _find_reposition_cover(data, state, attention, target_pos, t)
    local anchor, tracker, radius, follow = _follow_anchor(data)
    local threat_pos = _threat_position(attention, target_pos)
    if not (anchor and threat_pos) then
        return
    end

    local my_data = data.internal_data
    local min_distance = CONSTANTS.COVER_TACTICS_REPOSITION_MIN_DISTANCE
    local best, best_distance_sq
    local seen = {}

    local function consider(cover)
        local raw = cover and cover[1]
        if not raw or seen[raw] or _cover_matches(cover, my_data.in_cover) then
            return
        end
        seen[raw] = true

        if _recently_failed(state, cover, t) or not _cover_available(data, cover, anchor, radius)
                or not _facing_threat(cover, anchor, follow, threat_pos) then
            return
        end

        local offset, yaw = cover[5], cover[6]
        if not offset then
            offset, yaw = CopLogicAttack._get_cover_offset_pos(data, cover, threat_pos)
            if offset and not _position_available(data, offset, anchor, radius) then
                return
            end
        end

        local pos = offset or raw[1]
        local distance_sq = mvector3.distance_sq(data.m_pos, pos)
        if distance_sq < min_distance * min_distance
                or best_distance_sq and distance_sq >= best_distance_sq then
            return
        end

        if not _has_reposition_shot(data, attention, target_pos, raw[1], offset) then
            _remember_failure(state, cover, t)
            return
        end
        cover[5], cover[6] = offset, yaw
        best, best_distance_sq = cover, distance_sq
    end

    consider(my_data.best_cover)

    local group_state = managers.groupai and managers.groupai:state()
    local area = group_state and _tracker_valid(tracker)
            and group_state:get_area_from_nav_seg_id(tracker:nav_segment())
    if not (area and area.nav_segs) then
        return best
    end

    local lateral = mvector3.copy(anchor)
    mvector3.subtract(lateral, threat_pos)
    mvector3.set_z(lateral, 0)
    if mvector3.length_sq(lateral) < 1 then
        mvector3.set(lateral, data.m_pos)
        mvector3.subtract(lateral, threat_pos)
        mvector3.set_z(lateral, 0)
        if mvector3.length_sq(lateral) < 1 then
            return best
        end
    end
    mvector3.cross(lateral, lateral, math.UP)
    mvector3.set_length(lateral, CONSTANTS.COVER_TACTICS_LATERAL_OFFSET)
    mvector3.multiply(lateral, state.reposition_sign)
    state.reposition_sign = -state.reposition_sign

    for _ = 1, 2 do
        local desired_pos = mvector3.copy(anchor)
        mvector3.add(desired_pos, lateral)
        local candidate = managers.navigation:find_cover_in_nav_seg_3(
                area.nav_segs, CONSTANTS.COVER_TACTICS_COVER_SEARCH_RADIUS,
                desired_pos, threat_pos
        )
        if candidate then
            consider({ candidate })
        end
        mvector3.multiply(lateral, -1)
    end
    return best
end

local function _clear_walk(state)
    state.walk_action = nil
    state.walk_destination = nil
    state.remaining = nil
    state.path_deadline_t = nil
end

local function _track_walk(data, state, action, destination, t)
    state.walk_action = action
    state.walk_destination = destination
    state.remaining = mvector3.distance(data.m_pos, destination)
    state.path_deadline_t = t + CONSTANTS.COVER_TACTICS_PATH_TIMEOUT
end

local function _walk_stalled(data, state, t)
    local remaining = mvector3.distance(data.m_pos, state.walk_destination)
    if state.remaining - remaining >= CONSTANTS.COVER_TACTICS_PROGRESS_DISTANCE then
        state.remaining = remaining
        state.path_deadline_t = t + CONSTANTS.COVER_TACTICS_PATH_TIMEOUT
    end
    return t >= state.path_deadline_t
end

local function _stop_walk(data, state)
    local action = state.walk_action
    local my_data = data.internal_data
    if not action or my_data.advancing ~= action then
        return
    end

    if data.unit:movement():get_action(2) == action then
        state.stopping_walk = action
        data.brain:action_request({ type = "idle", body_part = 2 })
        state.stopping_walk = nil
    end
    if my_data.advancing == action then
        my_data.advancing = nil
        if my_data.walking_to_cover_shoot_pos == action then
            my_data.walking_to_cover_shoot_pos = nil
        elseif _cover_matches(my_data.moving_to_cover, state.expected_cover) then
            my_data.moving_to_cover = nil
        end
    end
end

local function _finish(data, state, t, reason, failed)
    _clear_walk(state)
    state.phase = "clear"
    state.reason = reason
    state.force_cover = false
    state.invalid_cover = nil
    state.expected_cover = nil
    state.return_cover = nil
    state.deferred_idle = nil
    state.searching = nil
    state.expose_until_t = nil
    state.expose_limit_t = nil
    state.blocked_since_t = nil
    state.next_lane_check_t = t
    state.next_reposition_t = failed and t + CONSTANTS.COVER_TACTICS_RETRY_DELAY or t
    data.internal_data.at_cover_shoot_pos = nil
end

local function _select_cover(data, state, cover, t)
    local my_data = data.internal_data
    if not _cover_matches(my_data.best_cover, cover) then
        CopLogicAttack._set_best_cover(data, my_data, cover)
    end
    state.expected_cover = cover
    state.force_cover = true
    state.path_deadline_t = t + CONSTANTS.COVER_TACTICS_PATH_TIMEOUT
    state.blocked_since_t = nil
    my_data.want_to_take_cover = true
end

local function _should_cancel_reposition(my_data, state)
    return not my_data.moving_to_cover
            and (state.danger and my_data.in_cover or not state.danger and state.lane ~= "blocked")
end

local function _release_cover(data, state)
    local my_data = data.internal_data
    local selected = state.expected_cover or state.return_cover
    if _cover_matches(my_data.best_cover, selected)
            and not _cover_matches(my_data.in_cover, selected)
    then
        CopLogicAttack._set_best_cover(data, my_data, nil)
    elseif _cover_matches(my_data.processing_cover_path, selected) then
        CopLogicAttack._cancel_cover_pathing(data, my_data)
    end
    if state.force_cover then
        my_data.want_to_take_cover = nil
    end
    state.force_cover = false
    state.expected_cover = nil
end

local function _fail_return(data, state, t, reason)
    _remember_failure(state, state.return_cover, t)
    _release_cover(data, state)
    _clear_walk(state)
    if state.return_retries >= CONSTANTS.COVER_TACTICS_RETURN_RETRIES then
        _finish(data, state, t, reason, true)
        return false
    end

    state.return_retries = state.return_retries + 1
    state.reason = reason
    state.next_reposition_t = t + CONSTANTS.COVER_TACTICS_RETRY_DELAY
    state.path_deadline_t = state.next_reposition_t + CONSTANTS.COVER_TACTICS_PATH_TIMEOUT
    return true
end

local function _try_return(data, state, t)
    local home = state.return_cover
    local my_data = data.internal_data
    if _cover_matches(my_data.in_cover, home) then
        _finish(data, state, t, "returned")
        return false
    end
    if t < state.next_reposition_t then
        return true
    end
    if not _can_start_movement(my_data, data.unit:movement()) then
        if t >= state.path_deadline_t then
            return _fail_return(data, state, t, "busy")
        end
        return true
    end

    if not _destination_valid(data, home) then
        return _fail_return(data, state, t, "unavailable")
    end

    state.reason = "return"
    _select_cover(data, state, home, t)
    return true
end

local function _begin_return(data, state, t, reason)
    _refresh_search_target(data, state)
    _clear_walk(state)
    state.phase = "returning"
    state.return_reason = reason
    state.return_retries = 0
    state.searching = nil
    state.expose_until_t = nil
    state.expose_limit_t = nil
    state.blocked_since_t = nil
    state.next_reposition_t = t
    state.path_deadline_t = t + CONSTANTS.COVER_TACTICS_PATH_TIMEOUT
    data.internal_data.at_cover_shoot_pos = nil
    return _try_return(data, state, t)
end

local function _restore_current_cover(data, state)
    local my_data = data.internal_data
    local home = state.return_cover
    if not my_data.best_cover and _cover_matches(my_data.in_cover, home) then
        local anchor, _, radius = _follow_anchor(data)
        if _cover_available(data, home, anchor, radius) then
            CopLogicAttack._set_best_cover(data, my_data, home)
        end
    end
end

local function _fail_transfer(data, state, t, reason)
    if state.phase == "returning" then
        return _fail_return(data, state, t, reason)
    end

    _remember_failure(state, state.expected_cover, t)
    _release_cover(data, state)
    if state.return_cover and not data.internal_data.in_cover then
        return _begin_return(data, state, t, reason)
    end
    _restore_current_cover(data, state)
    _finish(data, state, t, reason, true)
    return false
end

local function _advance_deferred_return(data, state, t)
    local my_data = data.internal_data
    if my_data.processing_cover_path or not _can_start_movement(my_data, data.unit:movement()) then
        return true
    end

    local cover = my_data.best_cover
    if not _destination_valid(data, cover) then
        return _fail_return(data, state, t, "unavailable")
    end
    if not my_data.cover_path then
        local search_id = tostring(data.unit:key()) .. "cover"
        if not data.brain:search_for_path_to_cover(search_id, cover[1], cover[5]) then
            return _fail_return(data, state, t, "path_failed")
        end
        my_data.cover_path_search_id = search_id
        my_data.processing_cover_path = cover
        return true
    end

    CopLogicAttack._chk_request_action_walk_to_cover(data, my_data)
    if not _is_current_assault(data, my_data) or my_data._bb_cover_tactics ~= state then
        return false
    end
    if not my_data.advancing then
        return _fail_return(data, state, t, "interrupted")
    end
    _track_walk(data, state, my_data.advancing, cover[5] or cover[1][1], t)
    return true
end

local function _update_transfer(data, state, t)
    local my_data = data.internal_data
    local expected = state.expected_cover
    if not expected then
        return _try_return(data, state, t)
    end
    if _cover_matches(my_data.in_cover, expected) then
        _finish(data, state, t, state.phase == "returning" and "returned" or "arrived")
        return false
    end

    if my_data.moving_to_cover then
        if not _cover_matches(my_data.moving_to_cover, expected)
                or not my_data.advancing
                or state.walk_action and state.walk_action ~= my_data.advancing
        then
            _finish(data, state, t, "replaced", true)
            return false
        end
        if not state.walk_action then
            _track_walk(data, state, my_data.advancing, expected[5] or expected[1][1], t)
        end
        if _walk_stalled(data, state, t) then
            _stop_walk(data, state)
            return _fail_transfer(data, state, t, "stalled")
        end
    elseif state.walk_action then
        return _fail_transfer(data, state, t, "interrupted")
    elseif not _cover_matches(my_data.best_cover, expected) then
        return _fail_transfer(data, state, t, "path_failed")
    elseif t >= state.path_deadline_t then
        return _fail_transfer(data, state, t, "timeout")
    elseif state.deferred_idle then
        return _advance_deferred_return(data, state, t)
    end
    return true
end

local function _abort_active_state(data, state, t)
    _refresh_search_target(data, state)
    _stop_walk(data, state)
    if state.force_cover or state.return_cover then
        _release_cover(data, state)
        _restore_current_cover(data, state)
    end
    _finish(data, state, t, "priority", true)
    state.target_key = nil
    state.verified = nil
    state.danger = nil
    state.lane = "-"
end

local function _try_stand_for_lane(data, state, attention, target_pos)
    if not data.unit:anim_data().crouch or _firing_height(data) ~= 150
            or data.unit:movement():chk_action_forbidden("stand")
            or not _shot_from_position(data, attention, data.m_pos, 150, target_pos)
            or not CopLogicAttack._chk_request_action_stand(data)
    then
        return false
    end

    state.phase = "standing"
    state.reason = "stand"
    return true
end

local function _try_lateral_peek(data, state, attention, target_pos, t)
    local my_data = data.internal_data
    local home = my_data.in_cover
    local tracker = data.unit:movement():nav_tracker()
    local anchor, _, radius = _follow_anchor(data)
    if not _tracker_valid(tracker) or not _cover_available(data, home, anchor, radius)
            or _recently_failed(state, home, t) then
        return false
    end

    local height = data.unit:anim_data().crouch and 80 or _firing_height(data)
    local min_distance = CONSTANTS.COVER_TACTICS_PEEK_MIN_DISTANCE
    for step = 1, 2 do
        my_data.cover_test_step = step
        local pos = CopLogicAttack._peek_for_pos_sideways(
                data, my_data, tracker, target_pos, height
        )
        my_data.cover_test_step = 3

        if pos and mvector3.distance_sq(pos, data.m_pos) >= min_distance * min_distance
                and _position_available(data, pos, anchor, radius)
                and _shot_from_position(data, attention, pos, height, target_pos)
        then
            local destination = mvector3.copy(pos)
            local path = { mvector3.copy(tracker:position()), destination }
            CopLogicAttack._chk_request_action_walk_to_cover_shoot_pos(data, my_data, path, "walk")
            if not _is_current_assault(data, my_data) or my_data._bb_cover_tactics ~= state then
                return true
            end
            local action = my_data.walking_to_cover_shoot_pos
            if action then
                state.return_cover = home
                state.phase = "peeking"
                state.searching = not attention.verified
                state.reason = state.searching and "search" or "peek"
                state.return_reason = nil
                state.return_retries = 0
                state.blocked_since_t = nil
                _track_walk(data, state, action, destination, t)
                return true
            end
        end
    end
    if attention.verified then
        _remember_failure(state, home, t)
    end
    return false
end

local function _begin_reposition(data, state, attention, target_pos, t)
    local cover = _find_reposition_cover(data, state, attention, target_pos, t)
    if not cover then
        state.next_reposition_t = t + CONSTANTS.COVER_TACTICS_RETRY_DELAY
        state.reason = "no_better_cover"
        return false
    end

    state.return_cover = data.internal_data.in_cover
    state.phase = "repositioning"
    state.reason = "better_lane"
    state.return_reason = nil
    state.return_retries = 0
    _select_cover(data, state, cover, t)
    return true
end

local function _enter_exposed(state, t)
    state.phase = "exposed"
    state.blocked_since_t = nil
    state.next_lane_check_t = t
    state.expose_limit_t = t + CONSTANTS.COVER_TACTICS_MAX_PEEK_DURATION
    if state.searching then
        state.reason = "search"
        state.expose_until_t = t + CONSTANTS.COVER_TACTICS_SEARCH_DURATION
    else
        state.reason = "fire"
        state.expose_until_t = t + CONSTANTS.COVER_TACTICS_PEEK_DURATION
    end
end

local function _update_peek(data, state, attention, changed, danger, t)
    local my_data = data.internal_data
    local reason = danger or (not attention and "no_target") or (changed and "new_target")
    if not reason and state.searching and attention.verified then
        state.searching = false
        if state.phase == "exposed" then
            state.reason = "fire"
            state.expose_until_t = math.min(t + CONSTANTS.COVER_TACTICS_PEEK_DURATION, state.expose_limit_t)
        end
    end
    if not reason and not attention.verified and not _remembered_position(attention, t) then
        reason = "expired"
    end

    if state.phase == "peeking" then
        if my_data.walking_to_cover_shoot_pos ~= state.walk_action then
            reason = reason or "interrupted"
        elseif _walk_stalled(data, state, t) then
            reason = "stalled"
        elseif not reason then
            return true
        end
        _stop_walk(data, state)
    elseif not reason then
        if state.lane == "clear" then
            state.blocked_since_t = nil
        else
            state.blocked_since_t = state.blocked_since_t or t
            if t >= state.blocked_since_t + CONSTANTS.COVER_TACTICS_EXPOSED_BLOCK_TIMEOUT then
                reason = state.searching and "not_found" or "blocked"
            end
        end
        if not reason and t >= state.expose_until_t then
            if state.expose_limit_t and t < state.expose_limit_t
                    and state.lane == "clear" and CombatHelper.can_fire_at(data, attention, nil, t)
            then
                state.expose_until_t = state.expose_limit_t
                state.reason = "extend"
            else
                reason = state.searching and "not_found" or "time"
            end
        end
    end

    if reason then
        if reason == "blocked" or reason == "stalled" or reason == "interrupted" then
            _remember_failure(state, state.return_cover, t)
        end
        return _begin_return(data, state, t, reason)
    end
    return true
end

local function _search_once(data, state, attention, target_pos, t)
    _record_search(state, attention, t)
    if data.internal_data.in_cover and _try_lateral_peek(data, state, attention, target_pos, t) then
        return true
    end

    _refresh_search_target(data, state)
    state.reason = "lost"
    state.blocked_since_t = nil
    return false
end

function CoverTactics:on_enter(data)
    local my_data = data and data.internal_data
    if not _is_current_assault(data, my_data) then
        return false
    end
    if _is_ordinary_player_follow(data.objective) then
        my_data.attitude = "engage"
    end
    if my_data.attitude ~= "engage" then
        return false
    end

    my_data.cover_test_step = 3
    my_data._bb_cover_tactics = _new_state(data, data.t or game_time())
    return true
end

function CoverTactics:on_exit(data)
    local my_data = data and data.internal_data
    local state = my_data and my_data._bb_cover_tactics
    if not state then
        return false
    end
    if state.deferred_idle and alive(data.unit) then
        _stop_walk(data, state)
    end
    my_data._bb_cover_tactics = nil
    return true
end

function CoverTactics:defer_idle(data, new_reaction)
    local my_data = data and data.internal_data
    local state = my_data and my_data._bb_cover_tactics
    if not state or not state.return_cover or not _is_current_assault(data, my_data)
            or (state.phase ~= "peeking" and state.phase ~= "exposed" and state.phase ~= "returning")
    then
        return false
    end

    if TeamAILogicBase._get_logic_state_from_reaction(data, new_reaction) ~= "idle" then
        state.deferred_idle = nil
        return false
    end

    local movement = alive(data.unit) and data.unit:movement()
    if not movement or my_data.attitude ~= "engage" or _movement_is_hard_blocked(data, my_data, movement) then
        return false
    end
    local _, objective_failed = CopLogicBase.is_obstructed(data, data.objective, nil, nil)
    if objective_failed then
        return false
    end

    state.deferred_idle = true
    return true
end

function CoverTactics:wants_to_take_cover(data, my_data, native_wants)
    local state = my_data and my_data._bb_cover_tactics
    if not state or not _is_current_assault(data, my_data) or my_data.attitude ~= "engage" then
        return native_wants
    end
    local movement = alive(data.unit) and data.unit:movement()
    if not movement or _movement_is_hard_blocked(data, my_data, movement) then
        if state.force_cover or state.return_cover then
            return false
        end
        return native_wants
    end

    local t = data.t or game_time()
    state.danger_t = t
    state.danger = _danger_reason(data, movement, t, native_wants)

    if state.return_cover and not state.force_cover then
        return false
    end
    local path = not my_data.moving_to_cover and my_data.cover_path
    if (state.force_cover or state.danger) and path then
        if not _can_start_movement(my_data, movement) then
            return false
        end
        if not _destination_valid(data, my_data.best_cover) then
            state.invalid_cover = my_data.best_cover
            return false
        end
    end

    if state.force_cover then
        if not _cover_matches(my_data.best_cover, state.expected_cover)
                or not my_data.moving_to_cover and t >= state.path_deadline_t then
            return false
        end
        local attention = data.attention_obj
        if state.phase == "repositioning" and (not _is_combat_attention(attention)
                or not attention.verified or UnitOps.attention_key(attention) ~= state.target_key)
        then
            return false
        end
        if state.phase == "repositioning" and path then
            local target_pos = _update_lane(data, state, movement, attention, t, true)
            if _should_cancel_reposition(my_data, state) then
                return false
            end

            local cover = my_data.best_cover
            local has_shot = target_pos and _has_reposition_shot(
                    data, attention, target_pos, cover[1][1], cover[5], path[#path]
            )
            if not has_shot and not state.danger then
                state.invalid_cover = cover
                return false
            end
        end
        return true
    end
    return native_wants or state.danger ~= nil and _is_combat_attention(data.attention_obj)
end

function CoverTactics:before_action_complete(data, action)
    local my_data = data and data.internal_data
    local state = my_data and my_data._bb_cover_tactics
    if not state or not _is_current_assault(data, my_data)
            or not action or action:type() ~= "walk" or state.stopping_walk == action
    then
        return
    end

    if my_data.advancing and my_data.advancing ~= action
            or state.walk_action and state.walk_action ~= action
    then
        return false
    end
    if state.phase == "peeking" and my_data.walking_to_cover_shoot_pos == action
            or state.force_cover and my_data.advancing == action
                    and _cover_matches(my_data.moving_to_cover, state.expected_cover)
    then
        return state
    end
end

function CoverTactics:after_action_complete(data, action, state)
    local my_data = data and data.internal_data
    if not state or not _is_current_assault(data, my_data) or my_data._bb_cover_tactics ~= state then
        return
    end

    local t = data.t or game_time()
    local movement = data.unit:movement()
    if my_data.attitude ~= "engage" or _movement_is_hard_blocked(data, my_data, movement) then
        _abort_active_state(data, state, t)
        return
    end

    if state.phase == "peeking" then
        if action:expired() then
            _clear_walk(state)
            my_data.at_cover_shoot_pos = true
            _enter_exposed(state, t)
            BB.CoopSystem.request_detection_refresh(data.unit)
        else
            _remember_failure(state, state.return_cover, t)
            _begin_return(data, state, t, "interrupted")
        end
    elseif state.force_cover then
        if action:expired() and _cover_matches(my_data.in_cover, state.expected_cover) then
            _finish(data, state, t, state.phase == "returning" and "returned" or "arrived")
        else
            _fail_transfer(data, state, t, "interrupted")
        end
    end
end

function CoverTactics:update(data)
    local my_data = data and data.internal_data
    local state = my_data and my_data._bb_cover_tactics
    if not state or not _is_current_assault(data, my_data) then
        return false
    end

    local pending_cover = my_data.processing_cover_path
    if (pending_cover and not _cover_matches(pending_cover, my_data.best_cover))
            or (my_data.cover_path and not my_data.best_cover) then
        CopLogicAttack._cancel_cover_pathing(data, my_data)
    end

    local movement = alive(data.unit) and data.unit:movement()
    if not movement then
        return false
    end

    local t = data.t or game_time()
    if my_data.attitude ~= "engage" or _movement_is_hard_blocked(data, my_data, movement) then
        if not state.suspended then
            _abort_active_state(data, state, t)
            state.suspended = true
        end
        return false
    end
    state.suspended = nil

    local attention = _is_combat_attention(data.attention_obj) and data.attention_obj or nil
    local target_pos, changed = _update_lane(data, state, movement, attention, t)
    if state.danger_t ~= t then
        state.danger = _danger_reason(data, movement, t,
                attention and my_data.want_to_take_cover and not state.force_cover)
    elseif not state.danger and (state.return_cover or target_pos and state.lane ~= "clear")
            and _reloading(data, movement) then
        state.danger = "reload"
    end
    local danger = state.danger

    if state.invalid_cover then
        local invalid = state.invalid_cover
        state.invalid_cover = nil
        if state.force_cover then
            return _fail_transfer(data, state, t, "unavailable")
        end
        if _cover_matches(my_data.best_cover, invalid) and not _cover_matches(my_data.in_cover, invalid) then
            CopLogicAttack._set_best_cover(data, my_data, nil)
        end
    end

    if state.phase == "returning" or state.phase == "repositioning" then
        if state.phase == "repositioning"
                and (changed or not state.verified or _should_cancel_reposition(my_data, state))
        then
            _stop_walk(data, state)
            _release_cover(data, state)
            _restore_current_cover(data, state)
            _finish(data, state, t, "cancelled")
            return false
        end
        return _update_transfer(data, state, t)
    end

    if state.phase == "peeking" or state.phase == "exposed" then
        return _update_peek(data, state, attention, changed, danger, t)
    end

    local lost = state.lane == "lost"
    if danger or not attention or state.lane == "-" or state.lane == "clear"
            or my_data.moving_to_cover or my_data.walking_to_cover_shoot_pos
            or lost and (not my_data.in_cover or state.searches[state.target_key])
    then
        _refresh_search_target(data, state)
        state.blocked_since_t = nil
        state.phase = "clear"
        state.reason = danger or (not attention and "no_target")
                or (my_data.moving_to_cover and "cover") or state.lane
        return false
    end

    if not target_pos then
        return false
    end
    state.phase = "blocked"
    state.reason = state.lane
    state.blocked_since_t = state.blocked_since_t or t
    if not _can_start_movement(my_data, movement) then
        return false
    end
    if not lost and _try_stand_for_lane(data, state, attention, target_pos) then
        return true
    end
    if t < state.blocked_since_t + CONSTANTS.COVER_TACTICS_BLOCKED_TIMEOUT
            or t < state.next_reposition_t then
        return true
    end
    if lost then
        return _search_once(data, state, attention, target_pos, t)
    end
    if my_data.in_cover and _try_lateral_peek(data, state, attention, target_pos, t) then
        return true
    end
    return _begin_reposition(data, state, attention, target_pos, t)
end

return CoverTactics
