local BB = _G.BB

local UnitOps = BB.UnitOps

local CombatHelper = BB.CombatHelper or {}
local owned_dyn_units = BB._owned_dyn_units or {}
local enemy_shield_check_mask
local friendly_bullet_collision_mask
local DEFAULT_TEAM_AI_FIRE_RANGE = 500
local walk_direction, target_direction = Vector3(), Vector3()

BB._owned_dyn_units = owned_dyn_units

local function _get_shield_mask()
    enemy_shield_check_mask = enemy_shield_check_mask
            or managers.slot and managers.slot:get_mask("enemy_shield_check")
    return enemy_shield_check_mask
end

function CombatHelper.shield_blocks(attacker, target_head_pos, mask)
    if not (attacker and target_head_pos and mask) then
        return false
    end

    local from = UnitOps.head_pos(attacker)
    if not from then
        return false
    end

    local ray = World:raycast(
            "ray", from, target_head_pos,
            "ignore_unit", attacker,
            "slot_mask", mask,
            "report"
    )
    return ray and true or false
end

function CombatHelper.shield_blocks_default(attacker, target_head_pos)
    return CombatHelper.shield_blocks(attacker, target_head_pos, _get_shield_mask())
end

local function _weapon_and_ap(unit, ap_only)
    local inventory = alive(unit) and unit.inventory and unit:inventory()
    local has_ap = inventory and inventory.has_ap_ammo and inventory:has_ap_ammo()
    if ap_only and has_ap then
        return nil, true
    end

    local weapon_unit = inventory and inventory.equipped_unit and inventory:equipped_unit()
    local weapon_base = weapon_unit and alive(weapon_unit) and weapon_unit.base and weapon_unit:base()
    local weapon_ap = weapon_base and weapon_base._is_team_ai and weapon_base._has_ap_rounds
    return weapon_base, (has_ap or weapon_ap) and true or false
end

function CombatHelper.has_ap_ammo(unit)
    local _, has_ap = _weapon_and_ap(unit, true)
    return has_ap
end

function CombatHelper.friendly_bullet_slotmask(mask)
    local slots = managers.slot
    friendly_bullet_collision_mask = friendly_bullet_collision_mask
            or slots and slots:get_mask("criminals_no_deployables", "harmless_criminals", "hostages")
    if not friendly_bullet_collision_mask then
        return mask
    end

    mask = mask or slots and slots:get_mask("bullet_impact_targets")
    return mask and mask - friendly_bullet_collision_mask
end

function CombatHelper.fire_lane_slotmask(unit)
    local weapon_base, has_ap = _weapon_and_ap(unit)
    local setup = weapon_base and weapon_base._setup
    local mask = weapon_base and weapon_base._bullet_slotmask or CombatHelper.friendly_bullet_slotmask()
    if mask and has_ap then
        local shield_mask = _get_shield_mask()
        mask = shield_mask and mask - shield_mask or mask
    end
    return mask, setup and setup.ignore_units or unit
end

function CombatHelper.is_shield_blocked(unit, position)
    return position ~= nil
            and not CombatHelper.has_ap_ammo(unit)
            and CombatHelper.shield_blocks_default(unit, position)
end

function CombatHelper.target_context(unit, attention, position, check_fire_lane)
    local flags = BB.classify_enemy(attention.unit, attention)

    local shield_blocked = (check_fire_lane ~= false or flags.shield)
            and CombatHelper.is_shield_blocked(unit, position)
            or false

    return { flags = flags, shield_blocked = shield_blocked }
end

local function _unit_attention(attention)
    if not attention or attention.unit and not alive(attention.unit) then
        return nil
    end
    return (attention.unit or attention.u_key) and attention or nil
end

function CombatHelper.enemy_attention(unit, brain, is_turret)
    local logic_data = brain and brain._logic_data
    local attention = _unit_attention(is_turret and brain and brain._attention_obj
            or logic_data and logic_data.attention_obj)
    if attention or not is_turret then
        return attention
    end

    local movement = unit.movement and unit:movement()
    return _unit_attention(movement and movement.attention and movement:attention())
end

function CombatHelper.is_enemy_firing(unit, brain)
    local logic_data = brain and brain._logic_data
    local internal = logic_data and logic_data.internal_data
    if (brain and brain._firing == true) or (internal and internal.firing == true) then
        return true
    end

    local anim = unit.anim_data and unit:anim_data()
    if anim and anim.fire == true then
        return true
    end

    local weapon = unit.weapon and unit:weapon()
    return weapon and weapon._shooting == true or false
end

local function _is_firing_near_unit(attention, unit)
    if not attention then
        return false
    end
    if UnitOps.attention_key(attention) == unit:key() then
        return true
    end

    local target_pos = attention.m_head_pos or UnitOps.head_pos(attention.unit)
    return target_pos and mvector3.distance(unit:movement():m_head_pos(), target_pos) < 500
end

local function _inactive_threat(enemy, t)
    local damage = enemy:character_damage()
    return damage and damage.dead and damage:dead() or BB.IntimidationSystem.is_attack_protected(enemy, t)
end

function CombatHelper.scan_reload_threats(data, coordinated)
    local unit = data.unit
    local t = coordinated and BB.Utils.game_time()
    local result = {
        nearby = 0,
        firing = 0,
        closest_dis = math.huge,
        closest_firing_dis = math.huge,
        closest_targeting_dis = math.huge,
        closest_dangerous_firing_dis = math.huge,
        visible = coordinated and {} or nil,
        required_cover = coordinated and {} or nil,
    }

    for raw_key, detected in pairs(data.detected_attention_objects or {}) do
        local enemy = detected.unit
        if detected.identified and detected.verified and alive(enemy) and UnitOps.are_foes(unit, enemy)
                and not (coordinated and _inactive_threat(enemy, t))
        then
            local dis = CombatHelper.attention_distance(data, detected)
            result.nearby = result.nearby + 1
            result.closest_dis = math.min(result.closest_dis, dis)

            local brain = enemy.brain and enemy:brain()
            local firing = CombatHelper.is_enemy_firing(enemy, brain)
            local flags = (coordinated or firing) and BB.classify_enemy(enemy, detected)
            local attention = firing and CombatHelper.enemy_attention(enemy, brain, flags.turret)
            if firing then
                result.firing = result.firing + 1
                result.closest_firing_dis = math.min(result.closest_firing_dis, dis)
                if dis < result.closest_targeting_dis and _is_firing_near_unit(attention, unit) then
                    result.closest_targeting_dis = dis
                end
                if flags.dozer or flags.taser or flags.cloaker then
                    result.closest_dangerous_firing_dis = math.min(result.closest_dangerous_firing_dis, dis)
                end
            end

            if coordinated then
                local key = tostring(raw_key)
                result.visible[key] = enemy
                if flags.tasing or flags.spooc_attack then
                    result.required_cover[key] = "urgent_uncovered"
                elseif firing and UnitOps.attention_key(attention) == unit:key() then
                    result.required_cover[key] = "under_fire"
                end
            end
        end
    end

    return result
end

local function _running_action(action)
    return action and not action:stopping() and action:haste() == "run"
end

function CombatHelper.is_team_ai_moving(unit, internal, anim)
    local movement = unit:movement()
    local lower = movement:get_action(2)
    if lower then
        return lower:type() == "walk"
    elseif movement:get_action(1) then
        return false
    end

    local advancing = internal and internal.advancing
    if advancing and not (advancing.expired and advancing:expired()) then
        return true
    end

    anim = anim or unit:anim_data()
    return anim and not anim.act and (anim.move or anim.walk or anim.run or anim.sprint) or false
end

local function _positive_range(value)
    return type(value) == "number" and value > 0 and value or nil
end

function CombatHelper.moving_fire_range(range)
    if type(range) == "table" then
        return _positive_range(range.far)
                or _positive_range(range.optimal)
                or _positive_range(range.close)
                or DEFAULT_TEAM_AI_FIRE_RANGE
    end
    return _positive_range(range) or DEFAULT_TEAM_AI_FIRE_RANGE
end

function CombatHelper.attention_distance(data, attention)
    local distance = attention.verified_dis or attention.dis
    if type(distance) == "number" and distance >= 0 then
        return distance
    end

    if data.m_pos and attention.m_pos then
        return mvector3.distance(data.m_pos, attention.m_pos)
    end
    return math.huge
end

function CombatHelper.native_aim_ranges(data, attention, anim)
    local range = data.internal_data and data.internal_data.weapon_range
    local far, close
    if not range then
        far = DEFAULT_TEAM_AI_FIRE_RANGE
    elseif type(range) == "table" then
        far, close = range.far, range.close
    elseif _positive_range(range) then
        far, close = range, range
    end

    if type(far) ~= "number" or (close and type(close) ~= "number") then
        return nil
    end
    if type(attention.verified_dis) ~= "number" or attention.verified_dis < 0 then
        return nil
    end
    if anim.run and (not close or type(attention.dis) ~= "number"
            or (attention.dis > close and not (data.m_pos and attention.m_pos)))
    then
        return nil
    end
    return far, close
end

local function _can_fire_with_native_aim(data, internal, anim, attention, reaction, t)
    local far, close = CombatHelper.native_aim_ranges(data, attention, anim)
    if not far then
        return false
    end

    if anim.run and attention.dis > close then
        local walk_to = data.unit:movement():get_walk_to_pos()
        if walk_to then
            mvector3.direction(walk_direction, data.m_pos, walk_to)
            mvector3.direction(target_direction, data.m_pos, attention.m_pos)
            if mvector3.dot(walk_direction, target_direction) < 0.6 then
                return false
            end
        end
    end

    local running = _running_action(internal.advancing)
    local firing_range = running and close or far
    local engage = internal.attitude == "engage"

    if (internal.weapon_range or engage) and attention.verified_dis < firing_range then
        return true
    end
    if engage and reaction == AIAttentionObject.REACT_SHOOT then
        return true
    end

    t = t or data.t or BB.Utils.game_time()
    local assault_t = attention.criminal_record and attention.criminal_record.assault_t
    if type(assault_t) == "number" and t - assault_t < 2 then
        return true
    end

    local damage = data.unit:character_damage()
    local last_sup_t = damage and damage.last_suppression_t and damage:last_suppression_t()
    return type(last_sup_t) == "number" and t - last_sup_t < 7 * (running and 0.3 or 1)
end

function CombatHelper.is_fire_lane_blocked(data, attention)
    local cover = data.internal_data and data.internal_data._bb_cover_tactics
    if not cover or cover.lane ~= "blocked" or cover.target_key == nil then
        return false
    end

    local key = UnitOps.attention_key(attention)
    return key ~= nil and tostring(cover.target_key) == tostring(key)
end

function CombatHelper.can_fire_at(data, attention, reaction, t)
    reaction = reaction or attention.reaction
    if not attention.verified or type(reaction) ~= "number"
            or reaction < AIAttentionObject.REACT_SHOOT
            or CombatHelper.is_fire_lane_blocked(data, attention)
    then
        return false
    end

    local internal = data.internal_data or {}
    local anim = data.unit:anim_data() or {}
    local moving = CombatHelper.is_team_ai_moving(data.unit, internal, anim)
    if data.char_tweak and data.char_tweak.no_move_and_shoot and (moving or anim.move or anim.act) then
        return false
    end

    if moving then
        return not data.cool and not internal.exiting and not internal.acting and not internal.reviving
                and CombatHelper.attention_distance(data, attention)
                <= CombatHelper.moving_fire_range(internal.weapon_range)
    end
    return _can_fire_with_native_aim(data, internal, anim, attention, reaction, t)
end

function CombatHelper.acquire_dyn_unit(unit_path)
    if type(unit_path) ~= "string" or unit_path == "" then
        return false
    end

    if owned_dyn_units[unit_path] then
        return true
    end

    local dyn_res = managers.dyn_resource
    local package_name = dyn_res and dyn_res.DYN_RESOURCES_PACKAGE
    if not (dyn_res and package_name) then
        return false
    end

    local resource_type = Idstring("unit")
    local resource_name = Idstring(unit_path)
    dyn_res:load(resource_type, resource_name, package_name, false)

    owned_dyn_units[unit_path] = {
        resource_type = resource_type,
        resource_name = resource_name,
        package_name = package_name,
    }

    return true
end

function CombatHelper.release_dyn_unit(unit_path)
    local resource = owned_dyn_units[unit_path]
    if not resource then
        return true
    end

    local dyn_res = managers.dyn_resource
    if not dyn_res then
        return false
    end

    dyn_res:unload(
            resource.resource_type,
            resource.resource_name,
            resource.package_name,
            false
    )
    owned_dyn_units[unit_path] = nil

    return true
end

function CombatHelper.release_all_dyn_units()
    local unit_paths = {}

    for unit_path in pairs(owned_dyn_units) do
        table.insert(unit_paths, unit_path)
    end

    local success = true

    for _, unit_path in ipairs(unit_paths) do
        if not CombatHelper.release_dyn_unit(unit_path) then
            success = false
        end
    end

    return success
end

BB.CombatHelper = CombatHelper
