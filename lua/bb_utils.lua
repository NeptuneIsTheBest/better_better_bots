local BB = _G.BB

local ENEMY_TWEAK_MAP = BB.ENEMY_TWEAK_MAP

local Utils = {}
local installed_methods = setmetatable({}, { __mode = "k" })

function Utils.log(msg, level)
    log(string.format("[Better Bots][%s] %s", level or "INFO", tostring(msg)))
end

local function install_method(target, method_name, handler, wrap_original)
    if type(target) ~= "table"
            or type(method_name) ~= "string"
            or type(handler) ~= "function"
    then
        error(string.format("Invalid method patch registration for %s", tostring(method_name)), 2)
    end

    local methods = installed_methods[target]
    if methods and methods[method_name] then
        return true
    end

    local replacement = handler
    if wrap_original then
        local original = Hooks:GetFunction(target, method_name)
        if type(original) ~= "function" then
            error(string.format("Method patch could not find %s", method_name), 2)
        end
        replacement = function(...)
            return handler(original, ...)
        end
    end

    Hooks:OverrideFunction(target, method_name, replacement)
    if not methods then
        methods = {}
        installed_methods[target] = methods
    end
    methods[method_name] = true
    return true
end

function Utils.install_method_patch(target, method_name, handler)
    return install_method(target, method_name, handler, true)
end

function Utils.install_method_override(target, method_name, handler)
    return install_method(target, method_name, handler, false)
end

function Utils.clamp(x, a, b)
    return math.min(math.max(x, a), b)
end

function Utils.game_time()
    return TimerManager:game():time()
end

function Utils.as_bool_from_item(item)
    return item and item:value() == "on"
end

function Utils.as_number_from_item(item, fallback)
    return item and tonumber(item:value()) or fallback
end

local UnitOps = {}

function UnitOps.attention_key(attention)
    if not attention then
        return nil
    end

    return attention.u_key or alive(attention.unit) and attention.unit:key() or nil
end

function UnitOps.clear_aim_cache(my_data)
    my_data._bb_aim_attention_kind = nil
    my_data._bb_aim_attention_key = nil
    my_data._bb_aim_attention_pos = nil
    my_data._bb_aim_stop_requested = nil
end

function UnitOps.head_pos(unit)
    local m = alive(unit) and unit:movement()
    return m and m:m_head_pos() or nil
end

function UnitOps.team(unit)
    if not alive(unit) then
        return nil
    end

    local mov = unit:movement()
    return mov and mov.team and mov:team()
end

function UnitOps.is_team_ai(unit)
    if not alive(unit) then
        return false
    end

    local groupai = managers.groupai
    if not groupai then
        return false
    end

    local state = groupai:state()
    return (state and state:is_unit_team_AI(unit)) or false
end

function UnitOps.has_tag(unit, tag)
    if not alive(unit) then
        return false
    end

    local base = unit:base()
    return (base and base.has_tag and base:has_tag(tag)) or false
end

function UnitOps.are_foes(a, b)
    local ta, tb = UnitOps.team(a), UnitOps.team(b)
    if not (ta and tb) then
        return false
    end

    return (ta.foes and ta.foes[tb.id]) or false
end

function UnitOps.health_ratio(unit)
    if not alive(unit) then
        return 0
    end

    local damage = unit:character_damage()
    if not damage then
        return 0
    end

    return damage.health_ratio and damage:health_ratio() or 0
end

function UnitOps.combat_status(unit)
    local result = {
        can_fight = false,
        is_alive = false,
        is_dead = false,
        is_downed = false,
        is_arrested = false,
        is_tased = false,
    }

    if not alive(unit) then
        return result
    end

    result.is_alive = true

    local damage = unit:character_damage()
    local movement = unit:movement()
    result.is_dead = damage
            and damage.dead
            and damage:dead()
            or false
    result.is_downed = damage
            and damage.need_revive
            and damage:need_revive()
            or false
    result.is_arrested = damage
            and damage.arrested
            and damage:arrested()
            or false
    result.is_tased = movement
            and movement.tased
            and movement:tased()
            or false
    result.can_fight = not result.is_dead
            and not result.is_downed
            and not result.is_arrested
            and not result.is_tased

    return result
end

function UnitOps.say(unit, line, important, skip_forced)
    if not alive(unit) then
        return
    end

    local snd = unit.sound and unit:sound()
    if snd and snd.say then
        snd:say(tostring(line), important, skip_forced)
    end
end

function UnitOps.play_redirect(unit, variant)
    local mov = alive(unit) and unit:movement()
    if not (mov and mov.play_redirect) then
        return
    end

    local redirect_state = mov:play_redirect(variant)
    if not redirect_state then
        return
    end

    local sess = managers.network and managers.network:session()
    if sess and Network:is_server() then
        sess:send_to_peers_synched("play_distance_interact_redirect", unit, variant)
    end

    return redirect_state
end

function UnitOps.is_surrendering(unit)
    if not alive(unit) then
        return false
    end

    local anim = unit:anim_data()
    if anim and (anim.hands_back or anim.surrender or anim.hands_tied) then
        return true
    end

    local brain = unit:brain()
    if brain and brain.surrendered and brain:surrendered() then
        return true
    end

    return false
end

function UnitOps.request_act(unit, variant, data)
    local mov = alive(unit) and unit:movement()
    if not (mov and not mov:chk_action_forbidden("action")) then
        return false
    end

    local brain = alive(unit) and unit:brain()
    if not brain then
        return false
    end

    local ok = brain:action_request({
        type = "act",
        variant = variant,
        body_part = 3,
        align_sync = true,
    })

    if ok and data and data.internal_data then
        data.internal_data.gesture_arrest = true
    end

    return ok
end

BB.Utils = Utils
BB.UnitOps = UnitOps
