local BB = _G.BB

local UnitOps = BB.UnitOps

local CombatHelper = BB.CombatHelper or {}
local owned_dyn_units = BB._owned_dyn_units or {}
local enemy_shield_check_mask
local fire_lane_mask, ap_fire_lane_mask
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

function CombatHelper.has_ap_ammo(unit)
    local inventory = alive(unit) and unit:inventory()
    if inventory and inventory.has_ap_ammo and inventory:has_ap_ammo() then
        return true
    end

    local weapon_unit = inventory and inventory.equipped_unit and inventory:equipped_unit()
    local weapon_base = alive(weapon_unit) and weapon_unit:base()

    return weapon_base
            and weapon_base._is_team_ai
            and weapon_base._has_ap_rounds
            and true
            or false
end

function CombatHelper.fire_lane_slotmask(unit)
    fire_lane_mask = fire_lane_mask
            or managers.slot and managers.slot:get_mask("bullet_impact_targets_no_criminals")
    if not fire_lane_mask or not CombatHelper.has_ap_ammo(unit) then
        return fire_lane_mask
    end

    if not ap_fire_lane_mask then
        local shield_mask = _get_shield_mask()
        ap_fire_lane_mask = shield_mask and fire_lane_mask - shield_mask
    end
    return ap_fire_lane_mask or fire_lane_mask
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

local function _running_action(action)
    return action and not action:stopping() and action:haste() == "run"
end

function CombatHelper.is_team_ai_running(unit, internal, anim)
    local walk = unit:movement():get_action(2)
    if walk then
        return walk:type() == "walk" and _running_action(walk)
    elseif internal and internal.advancing then
        return _running_action(internal.advancing)
    end

    anim = anim or unit:anim_data()
    return anim and anim.run or false
end

local function _positive_range(value)
    return type(value) == "number" and value > 0 and value or nil
end

function CombatHelper.running_fire_range(range)
    if type(range) == "table" then
        return _positive_range(range[BB.CONSTANTS.MOVE_SHOOT_RUNNING_RANGE])
                or _positive_range(range.optimal)
                or _positive_range(range.close)
                or _positive_range(range.far)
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

-- Native aim indexes these ranges and compares distances without nil checks.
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

    -- The run animation and advancing action can outlast the lower-body run.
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

    -- Without weapon data only the engage branch uses the default range to shoot.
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

function CombatHelper.can_fire_at(data, attention, reaction, t)
    reaction = reaction or attention.reaction
    if not attention.verified or type(reaction) ~= "number"
            or reaction < AIAttentionObject.REACT_SHOOT
    then
        return false
    end

    local internal = data.internal_data or {}
    local cover = internal._bb_cover_tactics
    local key = attention.u_key or attention.unit:key()
    if cover and tostring(cover.target_key) == tostring(key) and cover.lane == "blocked" then
        return false
    end

    local anim = data.unit:anim_data() or {}
    if data.char_tweak and data.char_tweak.no_move_and_shoot and (anim.move or anim.act) then
        return false
    end

    if CombatHelper.is_team_ai_running(data.unit, internal, anim) then
        return CombatHelper.attention_distance(data, attention)
                <= CombatHelper.running_fire_range(internal.weapon_range)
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
