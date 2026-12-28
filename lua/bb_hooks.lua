local BB = _G.BB
local Utils = BB.Utils
local CONSTANTS = BB.CONSTANTS
local UnitOps = BB.UnitOps
local CombatBehavior = BB.CombatBehavior
local CombatHelper = BB.CombatHelper
local IntimidationSystem = BB.IntimidationSystem
local CoopCacheManager = BB.CoopCacheManager
local EnemyClassifier = BB.EnemyClassifier
local RuntimeSettings = BB.RuntimeSettings
local HoldPosition = BB.HoldPosition
local CoverTactics = BB.CoverTactics
local MarkingSystem = BB.MarkingSystem
local RescueCoordinator = BB.RescueCoordinator
local ProactiveAttack = BB.ProactiveAttack
local StatusIcons = BB.StatusIcons
local DebugOverlay = BB.DebugOverlay

local install_method_patch = Utils.install_method_patch
local install_method_override = Utils.install_method_override
local game_time = Utils.game_time
local is_team_ai = UnitOps.is_team_ai
local unit_head_pos = UnitOps.head_pos
local safe_say = UnitOps.say
local move_shoot_watch_vec = Vector3()
local move_shoot_walk_vec = Vector3()
local AIM_ATTENTION_POS_EPSILON = CONSTANTS.AIM_ATTENTION_POS_EPSILON
local AIM_ATTENTION_POS_EPSILON_SQ = AIM_ATTENTION_POS_EPSILON
        * AIM_ATTENTION_POS_EPSILON

local function is_bot_weapons_active()
    return rawget(_G, "BotWeapons") ~= nil
end

local function is_reload_boost_active()
    return BB:get("combat", false) and not is_bot_weapons_active()
end

local function boosted_reload_speed(multiplier)
    return (multiplier or 1) * CONSTANTS.RELOAD_SPEED_MUL
end

local function refresh_looped_reload_settings(movement, action, boosted)
    local old_mul = boosted and 1 or CONSTANTS.RELOAD_SPEED_MUL
    if not action._looped_expire_t
            and movement._looped_reload_time and movement._reload_speed_multiplier
            and action._looped_expire_time == movement._looped_reload_time / old_mul
            and action._reload_speed == movement._reload_speed_multiplier * old_mul
    then
        action._reload_speed = movement:get_reload_speed_multiplier()
        action._looped_expire_time = movement:get_looped_reload_time()
    end
end

local function pack_results(...)
    return { n = select("#", ...), ... }
end

local function pcall_with_rescue_bag_check(movement, is_rescue, original, ...)
    local previous = movement._bb_rescue_bag_drop
    movement._bb_rescue_bag_drop = is_rescue or nil

    local results = pack_results(pcall(original, ...))

    movement._bb_rescue_bag_drop = previous
    return results
end

local function mask_up_on_alert(data, alert_data)
    if not data or not data.cool or not BB:get("maskup", false)
            or not CopLogicBase.is_alert_aggressive(alert_data[1])
    then
        return
    end

    local unit = data.unit
    local movement = alive(unit) and unit:movement()
    if movement then
        movement:set_cool(false)
    end
end

local function listen_for_mask_up_explosions(brain)
    if not brain._alert_listen_key then
        return
    end

    local function on_explosion(alert_data)
        if brain:is_active() and alert_data[5] ~= brain._unit then
            mask_up_on_alert(brain._logic_data, alert_data)
        end
    end

    local state = managers.groupai:state()
    state:add_alert_listener(
            brain._alert_listen_key,
            on_explosion,
            state:get_unit_type_filter("combatant"),
            { explosion = true },
            brain._unit:movement():m_head_pos()
    )
end

local function is_team_ai_move_shoot_unit(unit)
    return alive(unit) and is_team_ai(unit)
end

local function is_current_team_ai_travel(data, my_data, logic)
    return data
            and data.name == "travel"
            and my_data
            and data.internal_data == my_data
            and type(logic) == "table"
            and data.logic == logic
            and not my_data.exiting
end

local function request_team_ai_detection_update(data, t)
    local my_data = data.internal_data
    local task_key = my_data.detection_task_key

    if not task_key then
        return
    end

    managers.enemy:update_queue_task(
            task_key,
            nil,
            nil,
            t or game_time(),
            nil,
            true
    )
end

local function can_team_ai_watch_position_while_moving(data, movement, watch_pos)
    local walk_to_pos = movement and movement:get_walk_to_pos()

    if not (data and data.m_pos and walk_to_pos and watch_pos) then
        return false
    end

    mvector3.set(move_shoot_watch_vec, watch_pos)
    mvector3.subtract(move_shoot_watch_vec, data.m_pos)
    mvector3.set_z(move_shoot_watch_vec, 0)

    local watch_pos_dis = mvector3.normalize(move_shoot_watch_vec)

    mvector3.set(move_shoot_walk_vec, walk_to_pos)
    mvector3.subtract(move_shoot_walk_vec, data.m_pos)
    mvector3.set_z(move_shoot_walk_vec, 0)

    local walk_dis = mvector3.normalize(move_shoot_walk_vec)

    if watch_pos_dis <= 0 then
        return true
    elseif walk_dis <= 0 then
        return false
    end

    local watch_walk_dot = mvector3.dot(move_shoot_watch_vec, move_shoot_walk_vec)

    return watch_pos_dis < 500 or (watch_pos_dis < 1000 and watch_walk_dot > 0.85)
end

local function set_team_ai_attention_on_unit(data, my_data, focus_enemy, current)
    local attention_key = UnitOps.attention_key(focus_enemy)

    if not current or current.unit ~= focus_enemy.unit
            or current.handler ~= focus_enemy.handler
            or current.handler and (current.reaction or 0) < AIAttentionObject.REACT_AIM
    then
        CopLogicBase._set_attention(data, focus_enemy)
    end

    my_data.attention_unit = attention_key
    my_data._bb_aim_attention_kind = "unit"
    my_data._bb_aim_attention_key = attention_key
    my_data._bb_aim_attention_pos = nil
end

local function set_team_ai_attention_on_pos(data, my_data, focus_enemy, attention_pos)
    local attention_key = UnitOps.attention_key(focus_enemy)
    local cached_pos = my_data._bb_aim_attention_pos
    local needs_update = my_data._bb_aim_attention_kind ~= "pos"
            or my_data._bb_aim_attention_key ~= attention_key
            or not cached_pos
            or mvector3.distance_sq(cached_pos, attention_pos)
            >= AIM_ATTENTION_POS_EPSILON_SQ

    if needs_update then
        cached_pos = mvector3.copy(attention_pos)
        CopLogicBase._set_attention_on_pos(data, cached_pos)
    end

    my_data.attention_unit = cached_pos
    my_data._bb_aim_attention_kind = "pos"
    my_data._bb_aim_attention_key = attention_key
    my_data._bb_aim_attention_pos = cached_pos
end

local function reset_team_ai_attention(data, my_data)
    if my_data.attention_unit or my_data._bb_aim_attention_kind then
        CopLogicBase._reset_attention(data)
    end

    my_data.attention_unit = nil
    my_data._bb_aim_attention_kind = nil
    my_data._bb_aim_attention_key = nil
    my_data._bb_aim_attention_pos = nil
end

local function aim_at_cover_search(data, my_data, movement, t)
    local cover = my_data._bb_cover_tactics
    if not cover then
        return false
    end

    local focus = data.attention_obj
    if not focus or focus.verified or focus.nearly_visible or type(focus.verified_t) ~= "number"
            or t - focus.verified_t <= CONSTANTS.COOP_RECENT_VERIFY_GRACE or not BB:get("coop", false) then
        cover.search_attention = nil
        return false
    end

    local pos = CoverTactics:search_tracking_position(data, focus, focus.reaction, t)
    if (not pos and cover.search_attention ~= focus)
            or not BB.CoopSystem.is_teammate_combat_ready(data.unit) then
        cover.search_attention = nil
        return false
    end

    if pos then
        cover.search_attention = focus
        set_team_ai_attention_on_pos(data, my_data, focus, pos)
    else
        reset_team_ai_attention(data, my_data)
    end
    my_data.firing = movement._allow_fire or my_data.firing
    CopLogicAttack.aim_allow_fire(false, pos ~= nil, data, my_data)
    return true
end

local function reconcile_team_ai_combat_runtime(movement, my_data)
    local runtime_attention = movement:attention()

    if not runtime_attention then
        my_data.attention_unit = nil
        UnitOps.clear_aim_cache(my_data)
    elseif runtime_attention.unit then
        local runtime_key = runtime_attention.u_key or runtime_attention.unit:key()

        my_data.attention_unit = runtime_key

        if my_data._bb_aim_attention_kind
                and (my_data._bb_aim_attention_kind ~= "unit"
                or my_data._bb_aim_attention_key ~= runtime_key)
        then
            UnitOps.clear_aim_cache(my_data)
        end
    else
        local runtime_pos = runtime_attention.pos
        local cached_pos = my_data._bb_aim_attention_pos

        my_data.attention_unit = runtime_pos

        if my_data._bb_aim_attention_kind
                and (my_data._bb_aim_attention_kind ~= "pos"
                or not cached_pos
                or mvector3.distance_sq(cached_pos, runtime_pos)
                >= AIM_ATTENTION_POS_EPSILON_SQ)
        then
            UnitOps.clear_aim_cache(my_data)
        end
    end

    local upper_action = movement:get_action(3)
    local upper_action_type = upper_action and upper_action:type()

    my_data.shooting = upper_action_type == "shoot" and true or nil
    if not my_data.shooting then
        my_data._bb_aim_stop_requested = nil
    end

    my_data.firing = movement._allow_fire or nil
    return runtime_attention, upper_action_type
end

local function apply_team_ai_weapon_responsiveness(char_tweak)
    if not (char_tweak and type(char_tweak.weapon) == "table") then
        return
    end

    for _, usage_tweak in pairs(char_tweak.weapon) do
        if type(usage_tweak) == "table" then
            if type(usage_tweak.aim_delay) == "table" then
                usage_tweak.aim_delay = {
                    0,
                    CONSTANTS.TEAMAI_AIM_DELAY_MAX,
                }
            end

            if type(usage_tweak.focus_delay) == "number" then
                usage_tweak.focus_delay = math.min(usage_tweak.focus_delay, CONSTANTS.TEAMAI_FOCUS_DELAY)
            end
        end
    end
end

local function get_team_ai_player_color_limit()
    local chat_color_count = #tweak_data.chat_colors

    return math.max(math.min(tweak_data.max_players, chat_color_count - 1), 0)
end

local function get_team_ai_player_color_id(manager, unit)
    if not alive(unit) then
        return nil
    end

    local target_character = manager:character_by_unit(unit)
    if not (target_character and target_character.taken and target_character.data and target_character.data.ai) then
        return nil
    end

    local fallback_color_id = #tweak_data.chat_colors
    local player_color_limit = get_team_ai_player_color_limit()
    if player_color_limit < 1 then
        return fallback_color_id
    end

    local characters = manager:characters()
    local used_human_color_ids = {}

    for _, character in ipairs(characters) do
        if character and character.taken and character.data and not character.data.ai then
            local peer_id = character.peer_id
            if type(peer_id) == "number" and peer_id >= 1 and peer_id <= player_color_limit then
                used_human_color_ids[peer_id] = true
            end
        end
    end

    local next_color_id = 1

    for _, character in ipairs(characters) do
        if character and character.taken and character.data and character.data.ai and alive(character.unit) then
            while next_color_id <= player_color_limit and used_human_color_ids[next_color_id] do
                next_color_id = next_color_id + 1
            end

            local resolved_color_id = next_color_id <= player_color_limit and next_color_id or fallback_color_id
            if character == target_character then
                return resolved_color_id
            end

            if resolved_color_id and resolved_color_id <= player_color_limit then
                used_human_color_ids[resolved_color_id] = true
                next_color_id = next_color_id + 1
            end
        end
    end

    return fallback_color_id
end

local function get_head_target_pos(shoot_from_pos, attention)
    if not (attention and attention.unit and alive(attention.unit)) then
        return nil
    end
    local head_pos = unit_head_pos(attention.unit)
    if not head_pos then
        return nil
    end
    local new_target_pos = Vector3()
    mvector3.set(new_target_pos, head_pos)
    local new_target_vec = Vector3()
    local new_target_dis = mvector3.direction(new_target_vec, shoot_from_pos, new_target_pos)
    return new_target_pos, new_target_vec, new_target_dis
end

Hooks:Add("LocalizationManagerPostInit", "BB_LocalizationManager_PostInit", function(loc)
    local loc_dir = BB._path .. "loc/"
    local files = file.GetFiles(loc_dir)

    local lang_key = SystemInfo:language():key()
    for _, filename in pairs(files) do
        local lang = filename:match("^(.*)%.txt$")
        if lang and Idstring(lang):key() == lang_key then
            loc:load_localization_file(loc_dir .. filename)
            break
        end
    end

    loc:load_localization_file(BB._path .. "loc/english.txt", false)
end)

local installers = {}

installers["lib/managers/group_ai_states/groupaistatebase"] = function()
    Hooks:PostHook(GroupAIStateBase, "init", "BB_GroupAIStateBase_init_ApplyRuntimeSettings", function(self, ...)
        RuntimeSettings:apply_all()
    end)

    Hooks:PostHook(
            GroupAIStateBase,
            "on_simulation_ended",
            "BB_GroupAIStateBase_onSimulationEnded_ResetLevelState",
            function(self, ...)
                BB:reset_level_state()
            end)

    Hooks:PostHook(
            GroupAIStateBase,
            "on_criminal_recovered",
            "BB_GroupAIStateBase_onCriminalRecovered_RescueInteraction",
            function(self, unit, ...)
                RescueCoordinator.on_criminal_recovered(unit)
                BB.CoopSystem.on_criminal_changed(unit)
            end)

    if Network:is_server() then
        for _, method in ipairs({ "on_criminal_disabled", "on_criminal_neutralized", "unregister_criminal" }) do
            Hooks:PostHook(GroupAIStateBase, method, "BB_Coop_" .. method, function(self, unit)
                BB.CoopSystem.on_criminal_changed(unit)
            end)
        end

        Hooks:PostHook(GroupAIStateBase, "init", "BB_GroupAIStateBase_init_PreloadConcussion", function(self, ...)
            RuntimeSettings:apply_concussion(true)
        end)

        install_method_patch(
                GroupAIStateBase,
                "add_special_objective",
                function(original, self, so_id, objective_data, ...)
            local is_rescue = RescueCoordinator.prepare_rescue_special_objective(
                    self,
                    so_id,
                    objective_data
            )
            local result = original(self, so_id, objective_data, ...)

            if is_rescue then
                RescueCoordinator.on_rescue_special_objective_added(self, so_id)
            end

            return result
        end)

        install_method_patch(
                GroupAIStateBase,
                "upd_team_AI_distance",
                function(original, self, ...)
            RescueCoordinator.update(self)
            ProactiveAttack:update(self)

            if BB:get("keepstaying", false) then
                HoldPosition:apply_setting(self)
                HoldPosition:update_all(self)
                return
            end

            HoldPosition:apply_setting(self)

            return original(self, ...)
        end)

        install_method_patch(
                GroupAIStateBase,
                "on_criminal_objective_complete",
                function(original, self, unit, objective, ...)
            HoldPosition:prepare_objective_completion(unit, objective)

            return original(self, unit, objective, ...)
        end)

        install_method_patch(
                GroupAIStateBase,
                "chk_say_teamAI_combat_chatter",
                function(original, self, ...)
            if BB:get("chat", false) then
                return
            end
            return original(self, ...)
        end)

        install_method_override(GroupAIStateBase, "_get_balancing_multiplier", function(self, balance_multipliers, ...)
            if not balance_multipliers then return 1 end
            local nr_crim = 0
            for _, u_data in pairs(self:all_char_criminals()) do
                if not u_data.status then
                    nr_crim = nr_crim + 1
                end
            end

            nr_crim = math.clamp(nr_crim, 1, #balance_multipliers)
            return balance_multipliers[nr_crim]
        end)
    end
end

installers["lib/managers/hudmanagerpd2"] = function()
    Hooks:PostHook(
            HUDManager,
            "set_ai_stopped",
            "BB_HUDManager_setAIStopped_StatusIcon",
            function(self, ai_id, stopped, ...)
                StatusIcons:on_native_ai_stopped(ai_id, stopped)
            end)
end

installers["lib/units/player_team/teamaibase"] = function()
    if Network:is_server() then
        Hooks:PostHook(TeamAIBase, "post_init", "BB_TeamAIBase_postInit_SetupUpgrades", function(self, ...)
            self._upgrades = self._upgrades or {}
            self._upgrade_levels = self._upgrade_levels or {}

            local upgrades = {
                "intimidate_enemies",
                "empowered_intimidation_mul",
                "intimidation_multiplier",
                "civ_calming_alerts",
                "intimidate_aura",
                "civ_intimidation_mul",
            }

            local values = tweak_data.upgrades and tweak_data.upgrades.values
            local player_values = values and values.player
            for _, upgrade in ipairs(upgrades) do
                local levels = player_values and player_values[upgrade]
                if type(levels) == "table" and levels[1] ~= nil then
                    self:set_upgrade_value("player", upgrade, 1)
                elseif self._upgrades.player and self._upgrade_levels.player then
                    self._upgrades.player[upgrade] = nil
                    self._upgrade_levels.player[upgrade] = nil
                end
            end
        end)

        install_method_override(TeamAIBase, "set_upgrade_value", function(self, category, upgrade, level)
            self._upgrades = self._upgrades or {}
            self._upgrades[category] = self._upgrades[category] or {}

            local value = managers.player:upgrade_value_by_level(category, upgrade, level)
            self._upgrades[category][upgrade] = value

            self._upgrade_levels = self._upgrade_levels or {}
            self._upgrade_levels[category] = self._upgrade_levels[category] or {}
            self._upgrade_levels[category][upgrade] = level or 1
        end)

        install_method_override(TeamAIBase, "upgrade_value", function(self, category, upgrade)
            return self._upgrades and self._upgrades[category] and self._upgrades[category][upgrade]
        end)

        install_method_override(TeamAIBase, "upgrade_level", function(self, category, upgrade)
            return self._upgrade_levels and self._upgrade_levels[category] and self._upgrade_levels[category][upgrade]
        end)
    end
end

installers["lib/units/player_team/teamaidamage"] = function()
    if Network:is_server() then
        local health_multipliers = { nil, 2, 3 }

        Hooks:PostHook(TeamAIDamage, "init", "BB_TeamAIDamage_init_HealthBoost", function(self, unit)
            if not BB.FEATURE_FLAGS.HEALTH_MULTIPLIER then
                return
            end

            local health_idx = BB:get("health", 1)
            local multiplier = health_multipliers[health_idx]
            if multiplier then
                self._HEALTH_INIT = self._HEALTH_INIT * multiplier
                self._health = self._HEALTH_INIT
                self._HEALTH_TOTAL = self._HEALTH_INIT + self._HEALTH_BLEEDOUT_INIT
                self._HEALTH_TOTAL_PERCENT = self._HEALTH_TOTAL / 100
                self._health_ratio = self._health / self._HEALTH_INIT
            end
        end)

        Hooks:PostHook(TeamAIDamage, "_apply_damage", "BB_TeamAIDamage_applyDamage_SayHurt", function(self, ...)
            if not BB:get("doc", false) then
                return
            end

            local brain = self._unit:brain()
            if not (brain and brain._logic_data) then
                return
            end

            local my_data = brain._logic_data.internal_data
            if my_data and not my_data.said_hurt then
                if self._health_ratio and self._health_ratio <= 0.2 and not self:need_revive() then
                    my_data.said_hurt = true
                    safe_say(self._unit, "g80x_plu", true, true)
                end
            end
        end)

        Hooks:PostHook(TeamAIDamage, "_regenerated", "BB_TeamAIDamage_regenerated_ResetSaidHurt", function(self)
            if not BB:get("doc", false) then
                return
            end

            local brain = self._unit:brain()
            if brain and brain._logic_data then
                local my_data = brain._logic_data.internal_data
                if my_data then
                    my_data.said_hurt = false
                end
            end
        end)

        install_method_patch(
                TeamAIDamage,
                "_check_bleed_out",
                function(original, self)
                local was_bleed_out = self._bleed_out
                local result = original(self)

                if not was_bleed_out
                and self._bleed_out
                and self._to_dead_clbk_id
                and BB:get("instadwn", false)
                then
                    self._to_dead_t = TimerManager:game():time()
                    self._revive_reminder_line_t = nil

                    managers.enemy:reschedule_delayed_clbk(self._to_dead_clbk_id, self._to_dead_t)
                end

                return result
        end)

        install_method_override(TeamAIDamage, "friendly_fire_hit", function(self)
            return
        end)

        install_method_patch(
                TeamAIDamage,
                "accuracy_multiplier",
                function(original, self, ...)
                if BB:get("combat", false) then
                     local ThreatAssessment = BB.ThreatAssessment
                     local archetype = ThreatAssessment.get_weapon_archetype(self._unit)
                     local acc_mul = CONSTANTS.ACC_MUL_DEFAULT
                     if archetype == "sniper" then
                         acc_mul = CONSTANTS.ACC_MUL_SNIPER
                     elseif archetype == "assault_rifle" then
                         acc_mul = CONSTANTS.ACC_MUL_ASSAULT_RIFLE
                     elseif archetype == "lmg" then
                         acc_mul = CONSTANTS.ACC_MUL_LMG
                     end
                     return original(self, ...) * acc_mul
                end
                return original(self, ...)
        end)
    end
end

installers["lib/network/handlers/unitnetworkhandler"] = function()
    Hooks:PostHook(UnitNetworkHandler, "set_health", "BB_Coop_PlayerHealth", function(self, unit, percent, max_mul, sender)
        if Network:is_server() and alive(unit)
                and self._verify_gamestate(self._gamestate_filter.any_ingame)
        then
            BB.CoopSystem.on_player_health(unit, percent, self._verify_sender(sender))
        end
    end)

    local function notify_rescue_interaction(self, unit, sender, active, gamestate)
        if not Network:is_server()
                or not self._verify_gamestate(self._gamestate_filter[gamestate])
        then
            return
        end

        local peer = self._verify_sender(sender)
        if not peer then
            return
        end

        if gamestate ~= "any_ingame" then
            unit = managers.player and managers.player:player_unit()
        end

        if self._verify_character(unit) then
            RescueCoordinator.on_network_rescue_interaction(unit, peer, active)
        end
    end

    for _, method in ipairs({
        { "pause_bleed_out", true },
        { "unpause_bleed_out", false },
        { "pause_arrested_timer", true },
        { "unpause_arrested_timer", false },
    }) do
        local method_name, active = method[1], method[2]
        Hooks:PostHook(
                UnitNetworkHandler,
                method_name,
                "BB_UnitNetworkHandler_" .. method_name .. "_RescueInteraction",
                function(self, unit, sender)
                    if is_team_ai(unit) then
                        notify_rescue_interaction(self, unit, sender, active, "any_ingame")
                    end
                end)
    end

    Hooks:PostHook(
            UnitNetworkHandler,
            "start_revive_player",
            "BB_UnitNetworkHandler_startRevivePlayer_RescueInteraction",
            function(self, timer, sender)
                notify_rescue_interaction(
                        self, nil, sender, true, "downed"
                )
            end)

    for _, method in ipairs({
        { "interupt_revive_player", false, "downed" },
        { "start_free_player", true, "arrested" },
        { "interupt_free_player", false, "arrested" },
    }) do
        local method_name, active, gamestate = method[1], method[2], method[3]
        Hooks:PostHook(
                UnitNetworkHandler,
                method_name,
                "BB_UnitNetworkHandler_" .. method_name .. "_RescueInteraction",
                function(self, sender)
                    notify_rescue_interaction(
                            self, nil, sender, active, gamestate
                    )
                end)
    end

    Hooks:PostHook(
            UnitNetworkHandler,
            "interaction_set_waypoint_paused",
            "BB_UnitNetworkHandler_setWaypointPaused_RescueInteraction",
            function(self, unit, paused, sender)
                if not (Network:is_server() and alive(unit)) then
                    return
                end

                local base = unit:base()
                local interaction = unit:interaction()
                if base and base.is_husk_player and interaction
                        and (not paused
                        or interaction.tweak_data == "revive"
                        or interaction.tweak_data == "free")
                then
                    notify_rescue_interaction(self, unit, sender, paused, "any_ingame")
                end
            end)
end

installers["lib/units/beings/player/states/playerbleedout"] = function()
    if not Network:is_server() then
        return
    end

    install_method_patch(
            PlayerBleedOut,
            "on_rescue_SO_administered",
            function(original, self, revive_SO_data, receiver_unit, ...)
        local results = pcall_with_rescue_bag_check(
                receiver_unit:movement(), true, original, self, revive_SO_data, receiver_unit, ...
        )
        if not results[1] then
            error(results[2], 0)
        end

        return unpack(results, 2, results.n)
    end)
end

installers["lib/units/interactions/interactionext"] = function()
    if Network:is_server() then
        Hooks:PostHook(
                ReviveInteractionExt,
                "_at_interact_start",
                "BB_ReviveInteractionExt_atInteractStart_CancelOthers",
                function(self, player, ...)
                    if self.tweak_data == "revive" or self.tweak_data == "free" then
                        RescueCoordinator.on_rescue_interaction_started(self._unit, player)
                    end
                end
        )

        Hooks:PostHook(
                ReviveInteractionExt,
                "_at_interact_interupt",
                "BB_ReviveInteractionExt_atInteractInterrupt_RescueGuard",
                function(self, player, complete, ...)
                    if complete ~= true then
                        RescueCoordinator.on_rescue_interaction_interrupted(self._unit, player)
                        if self.tweak_data == "revive" or self.tweak_data == "free" then
                            RescueCoordinator.on_rescue_interaction(
                                    self._unit,
                                    player,
                                    false
                            )
                        end
                    end
                end
        )

        install_method_patch(
                ReviveInteractionExt,
                "remove_interact",
                function(original, self, ...)
            local results = pack_results(original(self, ...))
            local attempt = self._bb_rescue_interact_attempt

            if attempt then
                attempt.completed = true
            end

            return unpack(results, 1, results.n)
        end)

        install_method_patch(
                ReviveInteractionExt,
                "interact",
                function(original, self, player, ...)
            local is_rescue = self.tweak_data == "revive" or self.tweak_data == "free"
            if not is_rescue then
                RescueCoordinator.on_rescue_interaction_interrupted(self._unit, player)
                return original(self, player, ...)
            end

            local previous_attempt = self._bb_rescue_interact_attempt
            local attempt = {}
            self._bb_rescue_interact_attempt = attempt

            local results = pack_results(pcall(original, self, player, ...))

            self._bb_rescue_interact_attempt = previous_attempt

            if not results[1] or not attempt.completed then
                RescueCoordinator.on_rescue_interaction_interrupted(self._unit, player)
            end

            if not results[1] then
                error(results[2], 0)
            end

            if attempt.completed then
                self._tweak_data_at_interact_start = nil
                RescueCoordinator.on_rescue_interaction(
                        self._unit,
                        player,
                        true
                )
            end

            return unpack(results, 2, results.n)
        end)
    end
end

local configured_characters
local configured_gang_weapon
local configured_manager

installers["lib/managers/criminalsmanager"] = function()
    Hooks:PostHook(
            CriminalsManager,
            "on_peer_left",
            "BB_CriminalsManager_onPeerLeft_RescueInteraction",
            function(self, peer_id, ...)
                RescueCoordinator.on_peer_left(peer_id)
                BB.CoopSystem.on_peer_left(peer_id)
            end)

    install_method_patch(
            CriminalsManager,
            "character_color_id_by_unit",
            function(original, self, unit, ...)
            local team_ai_color_id = get_team_ai_player_color_id(self, unit)
            if team_ai_color_id then
                return team_ai_color_id
            end

            return original(self, unit, ...)
    end)

    local characters = tweak_data.character
    if characters ~= configured_characters then
        configured_characters = characters
        configured_gang_weapon = nil
        configured_manager = nil
    end

    local char_preset = characters.presets
    local gang_weapon = char_preset.weapon
            and (char_preset.weapon.bot_weapons or char_preset.weapon.gang_member)

    if gang_weapon and gang_weapon ~= configured_gang_weapon then
        for _, v in pairs(characters) do
            if type(v) == "table" and v.access == "teamAI1" then
                v.no_run_start = true
                v.no_run_stop = true
                v.always_face_enemy = true
                v.crouch_move = true
                apply_team_ai_weapon_responsiveness(v)

                if char_preset.hurt_severities and char_preset.hurt_severities.no_hurts then
                    v.damage.hurt_severity = char_preset.hurt_severities.no_hurts
                end

                if char_preset.move_speed and char_preset.move_speed.lightning then
                    v.move_speed = char_preset.move_speed.lightning
                end
            end
        end
    end

    configured_gang_weapon = gang_weapon

    if Network:is_server() and configured_manager ~= CriminalsManager then
        RuntimeSettings:apply_all()
        configured_manager = CriminalsManager
    end
end

installers["lib/tweak_data/playertweakdata"] = function()
    install_method_override(PlayerTweakData, "_set_singleplayer", function(self, ...)
        return
    end)
end

local friendly_weapon_user_mask

local function remove_friendly_characters_from_bullet_mask(self)
    local user_unit = self._setup and self._setup.user_unit
    if not (alive(user_unit) and self._bullet_slotmask) then
        return
    end

    friendly_weapon_user_mask = friendly_weapon_user_mask
            or managers.slot and managers.slot:get_mask("criminals_no_deployables", "harmless_criminals")
    if friendly_weapon_user_mask and user_unit:in_slot(friendly_weapon_user_mask) then
        self._bullet_slotmask = CombatHelper.friendly_bullet_slotmask(self._bullet_slotmask)
    end
end

local function record_team_ai_weapon_shot(self)
    local fired = Hooks:GetReturn()
    if not (fired and DebugOverlay:is_enabled()) then
        return
    end

    local user_unit = self._setup.user_unit
    if is_team_ai_move_shoot_unit(user_unit) then
        DebugOverlay:record_weapon_shot(user_unit)
    end
end

installers["lib/units/weapons/newnpcraycastweaponbase"] = function()
    Hooks:PostHook(
            NewNPCRaycastWeaponBase,
            "setup",
            "BB_NewNPCRaycastWeaponBase_setup_RemoveFriendlyMask",
            remove_friendly_characters_from_bullet_mask
    )
    Hooks:PostHook(
            NewNPCRaycastWeaponBase,
            "singleshot",
            "BB_NewNPCRaycastWeaponBase_singleshot_DebugOverlay",
            record_team_ai_weapon_shot
    )
    Hooks:PostHook(
            NewNPCRaycastWeaponBase,
            "trigger_held",
            "BB_NewNPCRaycastWeaponBase_triggerHeld_DebugOverlay",
            record_team_ai_weapon_shot
    )
end

installers["lib/units/weapons/npcraycastweaponbase"] = function()
    Hooks:PostHook(
            NPCRaycastWeaponBase,
            "setup",
            "BB_NPCRaycastWeaponBase_setup_RemoveFriendlyMask",
            remove_friendly_characters_from_bullet_mask
    )
    Hooks:PostHook(
            NPCRaycastWeaponBase,
            "singleshot",
            "BB_NPCRaycastWeaponBase_singleshot_DebugOverlay",
            record_team_ai_weapon_shot
    )
    Hooks:PostHook(
            NPCRaycastWeaponBase,
            "trigger_held",
            "BB_NPCRaycastWeaponBase_triggerHeld_DebugOverlay",
            record_team_ai_weapon_shot
    )
end

installers["lib/units/player_team/teamaimovement"] = function()
    if Network:is_server() then
        install_method_patch(
                TeamAIMovement,
                "set_should_stay",
                function(original, self, should_stay, ...)
            if not should_stay and HoldPosition:should_preserve_temporary_release(self._unit) then
                return
            end

            if should_stay then
                HoldPosition:capture(self._unit, true)
            end

            local result = original(self, should_stay, ...)

            if not should_stay then
                HoldPosition:clear(self._unit, true)
            end

            return result
        end)

        install_method_patch(
                TeamAIMovement,
                "on_SPOOCed",
                function(original, self, ...)
            local settings = Global.game_settings
            local is_non_public = settings.permission and settings.permission ~= "public"
            local is_offline = settings.single_player
            local cuff_enabled = BB:get("clkarrest", false) and (is_non_public or is_offline)

            if not cuff_enabled or managers.player:is_custom_cooldown_not_active("team", "crew_ai_counter_strike") then
                return original(self, ...)
            end

            self:on_cuffed()
            return true
        end)
    end

    install_method_patch(
            TeamAIMovement,
            "check_visual_equipment",
            function(original, self, ...)
                if is_bot_weapons_active() or BB:get("equip", false) then
                    return original(self, ...)
                end

                local lvl_td = tweak_data.levels[managers.job:current_level_id()]
                local bags = {
                    { g_medicbag = true },
                    { g_ammobag = true },
                }
                local bag = bags[math.random(#bags)]

                for k, v in pairs(bag) do
                    local mesh_obj = self._unit:get_object(Idstring(k))
                    if mesh_obj then
                        mesh_obj:set_visibility(v)
                    end
                end

                if lvl_td and not lvl_td.player_sequence then
                    local damage_ext = self._unit:damage()
                    if damage_ext then
                        damage_ext:run_sequence_simple("var_model_02")
                    end
                end
            end)

    install_method_patch(
            TeamAIMovement,
            "set_carrying_bag",
            function(original, self, unit, ...)
                original(self, unit, ...)

                if is_bot_weapons_active() or not managers.hud then
                    return
                end

                local unit_data = self._unit and self._unit:unit_data()
                local name_label_id = unit_data and unit_data.name_label_id
                local name_label = name_label_id and managers.hud:_get_name_label(name_label_id)

                if name_label and name_label.panel then
                    local bag_panel = name_label.panel:child("bag")
                    if bag_panel then
                        bag_panel:set_visible(unit and true or false)
                    end
                end
            end)

    install_method_patch(
            TeamAIMovement,
            "set_carry_speed_modifier",
            function(original, self, ...)
                original(self, ...)

                if self._carry_speed_modifier then
                    local modifier = math.min(1, self._carry_speed_modifier * CONSTANTS.BAG_SPEED_MUL)
                    self._carry_speed_modifier = modifier < 1 and modifier or nil
                end
            end)

    install_method_patch(
            TeamAIMovement,
            "get_reload_speed_multiplier",
            function(original, self, ...)
                local multiplier = original(self, ...)
                if not self._bb_reload_speed_applied and is_reload_boost_active() then
                    return boosted_reload_speed(multiplier)
                end
                return multiplier
            end)

    install_method_patch(
            TeamAIMovement,
            "get_looped_reload_time",
            function(original, self, ...)
                local duration = original(self, ...)
                if duration and is_reload_boost_active() then
                    return duration / CONSTANTS.RELOAD_SPEED_MUL
                end
                return duration
            end)

    install_method_patch(
            TeamAIMovement,
            "anim_clbk_start_reload_looped",
            function(original, self, ...)
                local action = self:get_action(3)
                if self._bb_reload_speed_applied or not (action and action._looped_expire_time) then
                    return original(self, ...)
                end

                local boosted = is_reload_boost_active()
                refresh_looped_reload_settings(self, action, boosted)

                local speed = action._reload_speed
                local previous = self._reload_speed_multiplier
                if not boosted or not speed or speed == previous then
                    return original(self, ...)
                end

                self._bb_reload_speed_applied = true
                self._reload_speed_multiplier = speed
                local results = pack_results(pcall(original, self, ...))
                self._reload_speed_multiplier = previous
                self._bb_reload_speed_applied = nil

                if not results[1] then
                    error(results[2], 0)
                end
                return unpack(results, 2, results.n)
            end)

    if Network:is_server() then
        install_method_patch(
                TeamAIMovement,
                "throw_bag",
                function(original, self, ...)
            local target_unit, reason = ...
            if self._bb_rescue_bag_drop and target_unit == nil and reason == nil then
                self._bb_rescue_bag_drop = nil

                local damage = self._unit:character_damage()
                local carry_type = self:carrying_bag() and self:carry_type_tweak()
                if damage and not damage:need_revive() and not damage:dead()
                        and carry_type and managers.player
                        and (carry_type.can_run
                            or managers.player:is_custom_cooldown_not_active("team", "crew_inspire"))
                then
                    return
                end
            end

            return original(self, ...)
        end)
    end
end

installers["lib/units/player_team/logics/teamailogicidle"] = function()
        if Network:is_server() then
            install_method_patch(
                    TeamAILogicIdle,
                    "_get_priority_attention",
                    function(original, data, attention_objects, reaction_func)
                local attention, priority_slot, reaction = CombatBehavior.find_priority_attention(
                        data,
                        attention_objects,
                        reaction_func,
                        original
                )

                if data.name == "assault"
                        and attention == nil
                        and priority_slot == nil
                then
                    priority_slot = 0
                end

                return attention, priority_slot, reaction
            end)

            install_method_patch(
                    TeamAILogicIdle,
                    "enter",
                    function(original, data, ...)
                local result = original(data, ...)

                RescueCoordinator.maybe_interrupt_rescue(data)
                if data.name == "idle" then
                    CombatBehavior.check_smart_reload(data)
                end

                return result
            end)

            install_method_patch(
                    TeamAILogicIdle,
                    "_upd_enemy_detection",
                    function(original, data, ...)
                local my_data = data.internal_data
                local result = original(data, ...)

                RescueCoordinator.maybe_interrupt_rescue(data)
                if data.name == "idle" and data.internal_data == my_data then
                    CombatBehavior.check_smart_reload(data)
                end

                return result
            end)

            Hooks:PreHook(
                    TeamAILogicIdle,
                    "on_alert",
                    "BB_TeamAILogicIdle_onAlert_MaskUp",
                    mask_up_on_alert
            )
    end
end

installers["lib/units/player_team/logics/teamailogictravel"] = function()
        if Network:is_server() then
            Hooks:PostHook(
                    TeamAILogicTravel,
                    "enter",
                    "BB_TeamAILogicTravel_enter_RefreshFire",
                    function(data)
                local my_data = data.internal_data
                if is_current_team_ai_travel(data, my_data, TeamAILogicTravel)
                        and my_data.detection_task_key and my_data.firing and not data.cool
                then
                    my_data._bb_travel_fire_pending = true
                    request_team_ai_detection_update(data, data.t)
                end
            end)

            install_method_patch(
                    TeamAILogicTravel,
                    "_determine_destination_occupation",
                    function(original, data, objective, ...)
                local occupation = RescueCoordinator.get_guard_destination_occupation(
                        data,
                        objective
                )
                if occupation then
                    return occupation
                end

                return original(data, objective, ...)
            end)

            install_method_override(
                    TeamAILogicTravel,
                    "_upd_enemy_detection",
                    function(data)
                local my_data = data and data.internal_data
                local logic = data and data.logic

                if not is_current_team_ai_travel(data, my_data, logic) then
                    return
                end

                my_data._bb_travel_fire_pending = nil
                data.t = game_time()

                local max_reaction = data.cool and AIAttentionObject.REACT_SURPRISED or nil
                local delay = CopLogicBase._upd_attention_obj_detection(
                        data,
                        AIAttentionObject.REACT_CURIOUS,
                        max_reaction
                )

                if not is_current_team_ai_travel(data, my_data, logic) then
                    return
                end

                local new_attention, _, new_reaction = TeamAILogicIdle._get_priority_attention(
                        data,
                        data.detected_attention_objects,
                        nil
                )

                if not is_current_team_ai_travel(data, my_data, logic) then
                    return
                end

                TeamAILogicBase._set_attention_obj(data, new_attention, new_reaction)

                if not is_current_team_ai_travel(data, my_data, logic) then
                    return
                end

                if new_attention then
                    local objective = data.objective
                    local _, obj_failed
                    local dont_exit = false

                    if data.unit:movement():chk_action_forbidden("walk")
                            and not data.unit:anim_data().act_idle
                    then
                        dont_exit = true
                    else
                        _, obj_failed = CopLogicBase.is_obstructed(
                                data,
                                objective,
                                nil,
                                new_attention
                        )
                    end

                    if not is_current_team_ai_travel(data, my_data, logic) then
                        return
                    end

                    if obj_failed and not dont_exit then
                        data.objective_failed_clbk(data.unit, data.objective)

                        if is_current_team_ai_travel(data, my_data, logic) then
                            CombatBehavior.check_smart_reload(data)
                        end

                        return
                    end
                end

                CopLogicAttack._upd_aim(data, my_data)

                if not is_current_team_ai_travel(data, my_data, logic) then
                    return
                end

                if not my_data._intimidate_t or my_data._intimidate_t + 2 < data.t then
                    local civ = TeamAILogicIdle.intimidate_civilians(data, data.unit, true, false)

                    if not is_current_team_ai_travel(data, my_data, logic) then
                        return
                    end

                    if civ then
                        my_data._intimidate_t = data.t

                        if not data.attention_obj then
                            CopLogicBase._set_attention_on_unit(data, civ)

                            if not is_current_team_ai_travel(data, my_data, logic) then
                                return
                            end

                            local key = "RemoveAttentionOnUnit" .. tostring(data.key)

                            CopLogicBase.queue_task(my_data, key, TeamAILogicTravel._remove_enemy_attention, {
                                data = data,
                                target_key = civ:key(),
                            }, data.t + 1.5)

                            if not is_current_team_ai_travel(data, my_data, logic) then
                                return
                            end
                        end
                    end
                end

                TeamAILogicAssault._chk_request_combat_chatter(data, my_data)

                if not is_current_team_ai_travel(data, my_data, logic) then
                    return
                end

                TeamAILogicIdle._upd_sneak_spotting(data, my_data)

                if not is_current_team_ai_travel(data, my_data, logic) then
                    return
                end

                CopLogicBase.queue_task(
                        my_data,
                        my_data.detection_task_key,
                        TeamAILogicTravel._upd_enemy_detection,
                        data,
                        data.t + delay
                )

                if is_current_team_ai_travel(data, my_data, logic) then
                    CombatBehavior.check_smart_reload(data)
                end
            end)
    end
end

local missing_turn_callbacks = setmetatable({}, { __mode = "k" })

installers["lib/units/enemies/cop/logics/coplogicattack"] = function()
        if Network:is_server() then
            install_method_patch(
                    CopLogicAttack,
                    "_update_cover",
                    function(original, data, ...)
                local cover = data.internal_data and data.internal_data._bb_cover_tactics
                if cover and data.name == "assault" and (cover.return_cover or cover.force_cover
                        or data.attention_obj and not data.attention_obj.verified)
                then
                    return
                end
                return original(data, ...)
            end)

            install_method_patch(
                    CopLogicAttack,
                    "_chk_wants_to_take_cover",
                    function(original, data, my_data, ...)
                if my_data and my_data._bb_cover_tactics then
                    return CoverTactics:wants_to_take_cover(data, my_data, original(data, my_data, ...))
                end

                return original(data, my_data, ...)
            end)

            install_method_patch(
                    CopLogicAttack,
                    "aim_allow_fire",
                    function(original, shoot, aim, data, my_data, ...)
                if shoot and CombatHelper.is_fire_lane_blocked(data, data.attention_obj)
                        and is_team_ai_move_shoot_unit(data.unit)
                then
                    shoot = false
                end

                if DebugOverlay:is_enabled() and is_team_ai_move_shoot_unit(data.unit) then
                    DebugOverlay:record_fire_decision(shoot, aim, data, my_data)
                end

                return original(shoot, aim, data, my_data, ...)
            end)

            Hooks:PostHook(
                    CopLogicAttack,
                    "aim_allow_fire",
                    "BB_CopLogicAttack_aimAllowFire_Coop",
                    function(shoot, aim, data, my_data)
                if is_team_ai_move_shoot_unit(data.unit) then
                    BB.CoopSystem.record_attention(data)
                end
            end)

            install_method_patch(
                    CopLogicAttack,
                    "_upd_aim",
                    function(original, data, my_data)
                local unit = data and data.unit

                if not is_team_ai_move_shoot_unit(unit) then
                    return original(data, my_data)
                end

                if not my_data or data.internal_data ~= my_data or my_data.exiting then
                    return
                end

                local logic = data.logic

                if type(logic) ~= "table" then
                    return
                end

                if type(logic.chk_should_turn) ~= "function" then
                    if not missing_turn_callbacks[logic] then
                        missing_turn_callbacks[logic] = true
                        Utils.log(string.format(
                                "Skipping Team AI aim in '%s': chk_should_turn is %s",
                                tostring(data.name),
                                type(logic.chk_should_turn)
                        ), "WARN")
                    end

                    return
                end

                local movement = unit:movement()

                local current, upper_type = reconcile_team_ai_combat_runtime(movement, my_data)
                if aim_at_cover_search(data, my_data, movement, data.t or game_time()) then
                    return
                end

                local focus_enemy = data.attention_obj
                local anim_data = unit:anim_data()
                if not CombatHelper.is_team_ai_moving(unit, my_data, anim_data) then
                    UnitOps.clear_aim_cache(my_data)

                    if focus_enemy and (focus_enemy.verified or focus_enemy.nearly_visible)
                            and not CombatHelper.native_aim_ranges(data, focus_enemy, anim_data)
                    then
                        return CopLogicAttack.aim_allow_fire(false, false, data, my_data)
                    end

                    local range = my_data.weapon_range
                    if type(range) == "number" and range > 0 then
                        my_data.weapon_range = { close = range, optimal = range, far = range }
                    end

                    return original(data, my_data)
                end

                local reaction = focus_enemy and focus_enemy.reaction
                local focus_unit = focus_enemy and focus_enemy.unit
                local focus_alive = alive(focus_unit)
                local brain = unit:brain()
                local shoot = false
                local aim = false
                local attention_pos

                if focus_alive and type(reaction) == "number" then
                    local verified = focus_enemy.verified == true
                    local look_pos = focus_enemy.last_verified_pos or focus_enemy.verified_pos

                    if reaction >= AIAttentionObject.REACT_AIM then
                        if verified then
                            aim = true
                            shoot = CombatHelper.can_fire_at(data, focus_enemy, reaction)
                        else
                            local target_dis = CombatHelper.attention_distance(data, focus_enemy)
                            local t = data.t or game_time()
                            local time_since_verification = focus_enemy.verified_t
                                    and t - focus_enemy.verified_t
                            local distance_lerp = math.min(
                                    math.max((target_dis - 500) / 600, 0),
                                    1
                            )
                            local tracking_window = math.lerp(5, 1, distance_lerp)
                            local recently_visible = focus_enemy.nearly_visible
                                    or time_since_verification
                                    and time_since_verification < tracking_window

                            if recently_visible and look_pos then
                                aim = true
                                attention_pos = look_pos
                            else
                                local expected_pos = CopLogicAttack._get_expected_attention_position(data, my_data)

                                if expected_pos
                                        and can_team_ai_watch_position_while_moving(
                                                data,
                                                movement,
                                                expected_pos
                                        )
                                then
                                    aim = true
                                    attention_pos = expected_pos
                                end
                            end
                        end
                    end

                    if not aim
                            and data.char_tweak
                            and data.char_tweak.always_face_enemy
                            and reaction >= AIAttentionObject.REACT_COMBAT
                    then
                        if verified then
                            aim = true
                        elseif look_pos
                                and can_team_ai_watch_position_while_moving(
                                        data,
                                        movement,
                                        look_pos
                                )
                        then
                            aim = true
                            attention_pos = look_pos
                        end
                    end

                    if aim and not verified and not attention_pos then
                        aim = false
                    end

                    if aim then
                        if verified then
                            set_team_ai_attention_on_unit(data, my_data, focus_enemy, current)
                        else
                            set_team_ai_attention_on_pos(data, my_data, focus_enemy, attention_pos)
                        end
                    end
                end

                if aim then
                    my_data._bb_aim_stop_requested = nil

                    if my_data.spooc_attack or my_data.acting or my_data.reviving
                            or movement:chk_action_forbidden("action")
                    then
                        shoot = false
                    elseif not my_data.shooting
                            and (not upper_type or upper_type == "idle")
                            and not anim_data.reload
                            and not anim_data.equip
                            and not anim_data.melee
                    then
                        local shoot_action = {
                            body_part = 3,
                            type = "shoot",
                        }

                        if brain:action_request(shoot_action) then
                            my_data.shooting = true
                        end
                    end
                else
                    shoot = false

                    if my_data.shooting and not my_data._bb_aim_stop_requested then
                        local new_action = anim_data.reload and {
                            body_part = 3,
                            type = "reload",
                        } or {
                            body_part = 3,
                            type = "idle",
                        }

                        if brain:action_request(new_action) then
                            my_data._bb_aim_stop_requested = true
                        end
                    elseif not my_data.shooting then
                        my_data._bb_aim_stop_requested = nil
                    end

                    reset_team_ai_attention(data, my_data)
                end

                if data.internal_data ~= my_data or my_data.exiting then
                    return
                end
                if shoot and not my_data.shooting then
                    shoot = false
                end

                CopLogicAttack.aim_allow_fire(shoot, aim, data, my_data)
            end)
        end
    end

installers["lib/units/player_team/logics/teamailogicassault"] = function()
        if Network:is_server() then
            install_method_override(TeamAILogicAssault, "check_smart_reload", CombatBehavior.check_smart_reload)

            Hooks:PostHook(
                    TeamAILogicAssault,
                    "enter",
                    "BB_TeamAILogicAssault_enter_CoverTactics",
                    function(data, ...)
                        CoverTactics:on_enter(data)
                    end
            )

            Hooks:PreHook(
                    TeamAILogicAssault,
                    "exit",
                    "BB_TeamAILogicAssault_exit_CoverTactics",
                    function(data, ...)
                        CoverTactics:on_exit(data)
                    end
            )

            install_method_patch(
                    TeamAILogicAssault,
                    "_chk_exit_attack_logic",
                    function(original, data, new_reaction, ...)
                if not CoverTactics:defer_idle(data, new_reaction) then
                    return original(data, new_reaction, ...)
                end
            end)

            install_method_override(TeamAILogicAssault, "find_enemy_to_mark", function()
                return nil
            end)

            Hooks:PostHook(
                    TeamAILogicAssault,
                    "_upd_enemy_detection",
                    "BB_TeamAILogicAssault_updEnemyDetection_Marking",
                    function(data, ...)
                        MarkingSystem.on_detection_updated(data)
                    end
            )

            install_method_patch(
                    TeamAILogicAssault,
                    "chk_should_turn",
                    function(original, data, my_data, ...)
                if HoldPosition:can_turn_in_place(data, my_data) then
                    return true
                end

                return original(data, my_data, ...)
            end)

            install_method_patch(
                    TeamAILogicAssault,
                    "action_complete_clbk",
                    function(original, data, action, ...)
                local state = CoverTactics:before_action_complete(data, action)
                if state == false then
                    return
                end
                local result = original(data, action, ...)
                if state then
                    CoverTactics:after_action_complete(data, action, state)
                end
                return result
            end)

            install_method_patch(
                    TeamAILogicAssault,
                    "update",
                    function(original, data, ...)
                if RescueCoordinator.update_solo_fallback(data) then
                    return
                end

                local my_data = data.internal_data
                local cover = my_data._bb_cover_tactics
                if cover and cover.deferred_idle and my_data.queued_tasks
                        and my_data.queued_tasks[my_data.detection_task_key]
                        and (not data.attention_obj or data.attention_obj.reaction <= AIAttentionObject.REACT_SCARED)
                then
                    CopLogicAttack._process_pathing_results(data, my_data)
                    return
                end
                local result = original(data, ...)

                if my_data ~= data.internal_data
                        or data.name ~= "assault"
                then
                    return result
                end

                local t = game_time()
                local unit = data.unit

                if cover and data.attention_obj and not data.attention_obj.verified then
                    local movement = unit:movement()
                    if my_data.firing or movement._allow_fire then
                        aim_at_cover_search(data, my_data, movement, t)
                    end
                end

                my_data._next_conc_eval_t = my_data._next_conc_eval_t or 0
                if t >= my_data._next_conc_eval_t then
                    my_data._next_conc_eval_t = t + CONSTANTS.CONC_EVAL_INTERVAL
                    if (not data._bb_conc_cooldown_t) or t >= data._bb_conc_cooldown_t then
                        if CombatBehavior.throw_concussion_grenade(data, unit) then
                            data._bb_conc_cooldown_t = t + CONSTANTS.CONC_COOLDOWN
                        end
                    end
                end

                if (not my_data.melee_t) or (my_data.melee_t + CONSTANTS.MELEE_CHECK_INTERVAL < t) then
                    my_data.melee_t = t

                    if (not data._bb_melee_cooldown_t) or t >= data._bb_melee_cooldown_t then
                        local retry_delay = CombatBehavior.execute_melee_attack(data, unit)

                        if retry_delay then
                            data._bb_melee_cooldown_t = t + retry_delay
                        end
                    end
                end

                if t >= (my_data._bb_next_reload_check_t or 0) then
                    my_data._bb_next_reload_check_t = t + CONSTANTS.RELOAD_CHECK_INTERVAL
                    CombatBehavior.check_smart_reload(data)
                end

                HoldPosition:update_combat_pose(data)

                return result
            end)

            Hooks:PostHook(
                    TeamAILogicAssault,
                    "update",
                    "BB_TeamAILogicAssault_update_CoverTactics",
                    function(data, ...)
                        CoverTactics:update(data)
                    end
            )

            Hooks:PostHook(
                    TeamAILogicAssault,
                    "update",
                    "BB_TeamAILogicAssault_update_CacheCleanup",
                    function(data, ...)
                        local t = game_time()
                        local next_cleanup_t = CoopCacheManager._next_cleanup_t or 0

                        if t >= next_cleanup_t then
                            CoopCacheManager._next_cleanup_t = t + CONSTANTS.CACHE_CLEANUP_INTERVAL
                            CoopCacheManager.cleanup_all(false)
                        end
                    end
            )

        end
    end

installers["lib/units/player_team/logics/teamailogicbase"] = function()
        if Network:is_server() then
            Hooks:PostHook(
                    TeamAILogicBase,
                    "_set_attention_obj",
                    "BB_TeamAILogicBase_setAttentionObj_CheckIntimidation",
                    function(data, new_att_obj, new_reaction)
                        BB.CoopSystem.record_attention(data)
                        IntimidationSystem.perform_interaction_check(data)
                    end
            )
        end
    end

installers["lib/units/enemies/cop/actions/upper_body/copactionreload"] = function()
    install_method_patch(
            CopActionReload,
            "init",
            function(original, self, action_desc, common_data, ...)
        if is_team_ai(common_data.unit) then
            self._looped_expire_time = common_data.ext_movement:get_looped_reload_time()
        end

        return original(self, action_desc, common_data, ...)
    end)

    install_method_patch(
            CopActionReload,
            "_play_reload",
            function(original, self, ...)
        if not self._looped_expire_time
                and self:type() == "shoot"
                and is_team_ai(self._unit)
                and not is_bot_weapons_active()
        then
            local movement = self._ext_movement
            local old_speed = movement._reload_speed_multiplier
            if not is_reload_boost_active() then
                old_speed = boosted_reload_speed(old_speed)
            end

            if self._reload_speed == old_speed then
                self._reload_speed = movement:get_reload_speed_multiplier()
            end
        end

        return original(self, ...)
    end)
end

installers["lib/units/enemies/cop/actions/upper_body/copactionshoot"] = function()
    install_method_patch(
            CopActionShoot,
            "on_attention",
            function(original, self, attention, ...)
                if self._bb_move_shoot_resume or self._bb_autofire_target then
                    self._bb_move_shoot_resume = nil
                    self._bb_autofire_target = nil
                end
                local result = original(self, attention, ...)

                if attention
                        and BB:get("reflex", false)
                        and is_team_ai_move_shoot_unit(self._unit)
                then
                    self._aim_transition = nil
                    self._get_target_pos = nil
                end

                return result
            end)

    local function remember_interrupted_autofire(action, t, moving, previous_shoot_t)
        local common = action._common_data
        local data = action._ext_brain and action._ext_brain._logic_data
        local internal = data and data.internal_data
        local target = action._bb_autofire_target
        if not internal or not alive(target) or common.is_suppressed
                or not action._attention or action._attention.unit ~= target
                or action._shoot_t <= t or previous_shoot_t > t
        then
            return
        end

        local turning = moving and common.allow_fire and not action._modifier_on
        local starting_travel = not common.allow_fire and internal._bb_travel_fire_pending
        if turning or starting_travel then
            action._bb_move_shoot_resume = {
                target = target,
                weapon = action._weapon_base,
                expires_t = t + CONSTANTS.MOVE_SHOOT_RESUME_WINDOW,
                pause_t = action._shoot_t,
                previous_shoot_t = previous_shoot_t,
            }
        end
    end

    local function try_resume_autofire(action, t, aimed)
        local resume = action._bb_move_shoot_resume
        local common = action._common_data
        local anim = action._ext_anim
        local data = action._ext_brain and action._ext_brain._logic_data
        local internal = data and data.internal_data
        local focus = data and data.attention_obj
        local target = resume.target
        local weapon = action._weapon_base

        if t > resume.expires_t or action._shoot_t ~= resume.pause_t
                or not internal or internal.exiting or internal.acting or internal.reviving
                or data.cool or common.is_suppressed or anim.reload or anim.equip or anim.melee
                or weapon ~= resume.weapon or weapon:clip_empty()
                or not alive(target) or not focus or focus.unit ~= target or not focus.verified
                or not common.allow_fire and not internal._bb_travel_fire_pending
        then
            action._bb_move_shoot_resume = nil
            return
        end
        if not aimed or not common.allow_fire then
            return
        end

        local damage = target:character_damage()
        if action._ext_movement:chk_action_forbidden("action")
                or damage and damage.dead and damage:dead()
                or IntimidationSystem.is_attack_protected(target, t)
                or not CombatHelper.can_fire_at(data, focus, nil, t)
        then
            action._bb_move_shoot_resume = nil
            return
        end

        if weapon._next_fire_allowed and Application:time() < weapon._next_fire_allowed then
            return
        end
        action._bb_move_shoot_resume = nil
        action._shoot_t = resume.previous_shoot_t
        action._mod_enable_t = 0
    end

    local function install_team_ai_ik_update_patch(method_name)
        install_method_patch(
                CopActionShoot,
                method_name,
                function(original, self, target_vec, fwd_dot, t, ...)
                    local updated_target_vec = original(self, target_vec, fwd_dot, t, ...)

                    if self._bb_move_shoot_resume then
                        try_resume_autofire(self, t, updated_target_vec)
                    end

                    if updated_target_vec
                            and BB:get("reflex", false)
                            and is_team_ai_move_shoot_unit(self._unit)
                    then
                        self._mod_enable_t = 0
                    end

                    return updated_target_vec
                end)
    end

    install_team_ai_ik_update_patch("_upd_ik_spine")
    install_team_ai_ik_update_patch("_upd_ik_r_arm")

    local function prepare_team_ai_continuous_autofire(action)
        if not action._automatic_weap
                or not action._w_usage_tweak.autofire_rounds
        then
            return false
        end

        if action._falloff ~= action._bb_continuous_autofire_falloff then
            local continuous_falloff = deep_clone(action._falloff)

            for _, range_data in ipairs(continuous_falloff) do
                range_data.mode = { 0, 0, 0, 1 }
            end

            action._bb_continuous_autofire_falloff = continuous_falloff
            action._falloff = continuous_falloff
        end

        return true
    end

    local function team_ai_shoot_lod()
        return CONSTANTS.TEAMAI_SHOOT_LOD_FORCE
    end

    local function update_team_ai_shoot_action(original, action, t, moving)
        local ext_base = action._ext_base
        if not moving or ext_base:lod_stage() == CONSTANTS.TEAMAI_SHOOT_LOD_FORCE then
            return original(action, t)
        end

        local original_lod_stage = rawget(ext_base, "lod_stage")
        rawset(ext_base, "lod_stage", team_ai_shoot_lod)

        local ok, result = pcall(original, action, t)

        rawset(ext_base, "lod_stage", original_lod_stage)

        if not ok then
            error(result, 0)
        end

        return result
    end

    install_method_patch(
            CopActionShoot,
            "update",
            function(original, self, t)
                if not is_team_ai_move_shoot_unit(self._unit) then
                    return original(self, t)
                end

                local continuous_autofire = prepare_team_ai_continuous_autofire(self)
                local was_autofiring = self._autofiring ~= nil
                local previous_shots = self._autoshots_fired
                local previous_shoot_t = self._shoot_t
                local data = self._ext_brain and self._ext_brain._logic_data
                local moving = CombatHelper.is_team_ai_moving(self._unit, data and data.internal_data, self._ext_anim)
                local result = update_team_ai_shoot_action(original, self, t, moving)

                if continuous_autofire then
                    if not was_autofiring and self._autofiring ~= nil then
                        self._autofiring = math.huge
                        self._bb_autofire_target = nil
                    elseif was_autofiring and not self._autofiring then
                        remember_interrupted_autofire(self, t, moving, previous_shoot_t)
                        self._bb_autofire_target = nil
                    elseif self._autofiring and self._autoshots_fired ~= previous_shots then
                        self._bb_autofire_target = self._attention and self._attention.unit
                    end
                end

                return result
            end)

    install_method_patch(
            CopActionShoot,
            "_get_target_pos",
            function(original, self, shoot_from_pos, attention, ...)
                local target_pos, target_vec, target_dis, autotarget = original(self, shoot_from_pos, attention, ...)

                if not BB:get("combat", false) or not is_team_ai(self._unit) then
                    return target_pos, target_vec, target_dis, autotarget
                end

                local new_target_pos, new_target_vec, new_target_dis = get_head_target_pos(shoot_from_pos, attention)
                if new_target_pos then
                    return new_target_pos, new_target_vec, new_target_dis, autotarget
                end

                return target_pos, target_vec, target_dis, autotarget
            end
    )

    install_method_patch(
            CopActionShoot,
            "_get_transition_target_pos",
            function(original, self, shoot_from_pos, attention, t, ...)
                local target_pos, target_vec, target_dis, autotarget = original(self, shoot_from_pos, attention, t, ...)

                if not BB:get("combat", false) or not is_team_ai(self._unit) then
                    return target_pos, target_vec, target_dis, autotarget
                end

                local new_target_pos, new_target_vec, new_target_dis = get_head_target_pos(shoot_from_pos, attention)
                if new_target_pos then
                    if self._aim_transition then
                        local transition = self._aim_transition
                        local prog = (t - transition.start_t) / transition.duration
                        if prog < 1 then
                            prog = math.bezier({0, 0, 1, 1}, prog)
                            mvector3.lerp(new_target_vec, transition.start_vec, new_target_vec, prog)
                        end
                    end
                    return new_target_pos, new_target_vec, new_target_dis, autotarget
                end

                return target_pos, target_vec, target_dis, autotarget
            end
    )
end

installers["lib/units/enemies/cop/copbrain"] = function()
        if Network:is_server() then
            Hooks:PostHook(CopBrain, "convert_to_criminal", "BB_CopBrain_convertToCriminal_SetCharTweak", function(self, ...)
                BB.CoopSystem.remove_target(self._unit:key())
                if self._logic_data and self._logic_data.char_tweak then
                    local char_tweak = deep_clone(self._logic_data.char_tweak)
                    char_tweak.access = "teamAI1"
                    char_tweak.always_face_enemy = true
                    self._logic_data.char_tweak = char_tweak
                end
            end)
        end
    end

installers["lib/units/enemies/cop/copdamage"] = function()
        if Network:is_server() then
            local function handle_taser_damage(self, variant)
                if variant == "taser_tased" or variant == 5 then
                    if not EnemyClassifier.is_special(self._unit) then
                        BB:add_cop_to_intimidation_list(self._unit:key(), self._unit)
                    end
                end
            end

            Hooks:PostHook(
                    CopDamage,
                    "damage_melee",
                    "BB_CopDamage_damageMelee_AddToIntimList",
                    function(self, attack_data, ...)
                        if attack_data then
                            handle_taser_damage(self, attack_data.variant)
                        end
                    end
            )

            Hooks:PostHook(
                    CopDamage,
                    "sync_damage_melee",
                    "BB_CopDamage_syncDamageMelee_AddToIntimList",
                    function(self, attacker_unit, damage_percent, damage_effect_percent, i_body, hit_offset_height, variant, death)
                        handle_taser_damage(self, variant)
                    end
            )

            Hooks:PreHook(
                    CopDamage,
                    "damage_bullet",
                    "BB_CopDamage_damageBullet_SimpleDamage",
                    function(self, attack_data, ...)
                        if attack_data.attacker_unit
                        and alive(attack_data.attacker_unit)
                        and is_team_ai(attack_data.attacker_unit)
                        and attack_data.damage
                        then
                            local dmg_mul = BB.ThreatAssessment.get_archetype_damage_multiplier(attack_data.attacker_unit)
                            attack_data.damage = attack_data.damage * dmg_mul
                        end
                    end
            )

            Hooks:PreHook(
                    CopDamage,
                    "die",
                    "BB_CopDamage_die_PreClearPickup",
                    function(self, attack_data, ...)
                        if BB:get("ammo", false) and attack_data then
                            local attacker_unit = attack_data.attacker_unit
                            if alive(attacker_unit)
                                    and is_team_ai(attacker_unit)
                                    and self._pickup == "ammo"
                            then
                                self:set_pickup(nil)
                            end
                        end
                    end
            )

            Hooks:PostHook(
                    CopDamage,
                    "die",
                    "BB_CopDamage_die_PostCleanupState",
                    function(self, attack_data, ...)
                        local unit = self._unit
                        local u_key = alive(unit) and unit:key()

                        if u_key then
                            local u_key_str = tostring(u_key)

                            BB:clear_cop_state(u_key)

                            if EnemyClassifier._cache_manager then
                                EnemyClassifier._cache_manager:clear(u_key_str)
                            end

                            BB.CoopSystem.remove_target(u_key_str)
                        end
                    end
            )
        end
    end

installers["lib/units/enemies/cop/logics/coplogicbase"] = function()
        if Network:is_server() then
            local REACT_COMBAT = AIAttentionObject.REACT_COMBAT
            local REACT_IDLE = AIAttentionObject.REACT_IDLE
            local REACT_SURPRISED = AIAttentionObject.REACT_SURPRISED
            local REFLEX_DETECTION_DELAY = CONSTANTS.REFLEX_DETECTION_DELAY
            local mvec3_copy = mvector3.copy
            local mvec3_dis = mvector3.distance
            local mvec3_dis_sq = mvector3.distance_sq
            local mvec3_set = mvector3.set

            local function get_reflex_reaction(settings, attention_info, my_team, max_reaction)
                local reaction = settings.reaction or REACT_IDLE

                if reaction < REACT_COMBAT
                        and (max_reaction == nil or max_reaction >= REACT_COMBAT)
                then
                    local their_team = settings.team
                            or UnitOps.team(attention_info and attention_info.unit)
                    local foes = my_team and my_team.foes

                    if their_team and foes and foes[their_team.id] then
                        reaction = REACT_COMBAT
                    end
                end

                return reaction
            end

            local function get_reflex_settings(att_obj, settings, reaction)
                if reaction == settings.reaction then
                    return settings
                end

                local current_settings = att_obj and att_obj.settings
                if current_settings
                        and current_settings.reaction == reaction
                        and att_obj._bb_reflex_settings_source == settings
                        and att_obj._bb_reflex_settings_override == current_settings
                then
                    return current_settings
                end

                local detected_settings = clone(settings)
                detected_settings.reaction = reaction

                return detected_settings
            end

            local function clear_reflex_state(data)
                local changed = false

                data._bb_reflex_active = nil
                data._bb_reflex_next_scan_t = nil

                for _, att_obj in pairs(data.detected_attention_objects or {}) do
                    local source_settings = att_obj._bb_reflex_settings_source
                    local override_settings = att_obj._bb_reflex_settings_override

                    if source_settings
                            and override_settings
                            and att_obj.settings == override_settings
                    then
                        changed = true
                        att_obj.settings = source_settings
                        att_obj.reaction = source_settings.reaction
                    end

                    att_obj._bb_reflex_settings_source = nil
                    att_obj._bb_reflex_settings_override = nil
                    att_obj._bb_reflex_next_focus_verify_t = nil
                end

                return changed
            end

            local function is_reflex_observer(data, unit)
                local cached = data._bb_reflex_is_team_ai

                if cached == nil then
                    cached = is_team_ai(unit) and true or false
                    data._bb_reflex_is_team_ai = cached
                end

                return cached
            end

            local function is_reflex_candidate(att_obj, u_key, focus_key, t)
                if not att_obj or not att_obj.identified or not att_obj.verified then
                    return true
                end

                return u_key == focus_key
                        and t >= (att_obj._bb_reflex_next_focus_verify_t or 0)
            end

            local function is_reflex_in_range(my_data, settings, my_pos, attention_pos)
                local detection = my_data and my_data.detection
                local max_dis = detection and detection.dis_max

                if type(max_dis) ~= "number" or max_dis <= 0 then
                    return false
                end

                local settings_max_dis = settings.max_range
                if type(settings_max_dis) == "number" then
                    max_dis = math.min(max_dis, settings_max_dis)
                end

                local settings_detection = settings.detection
                local range_mul = settings_detection and settings_detection.range_mul
                if type(range_mul) == "number" then
                    max_dis = max_dis * range_mul
                end

                return max_dis > 0
                        and mvec3_dis_sq(my_pos, attention_pos) < max_dis * max_dis
            end

            local function set_reflex_unverified(att_obj, vis_ray, t, is_focus)
                if not att_obj then
                    return false
                end

                local changed = att_obj.verified == true

                att_obj.verified = false
                att_obj.vis_ray = vis_ray and (vis_ray.dis or vis_ray.distance) or nil

                if is_focus then
                    att_obj._bb_reflex_next_focus_verify_t = t + REFLEX_DETECTION_DELAY
                end

                return changed
            end

            local function set_reflex_verified(
                    data,
                    detected_obj,
                    u_key,
                    attention_info,
                    settings,
                    reaction,
                    attention_pos,
                    my_pos,
                    t,
                    is_focus
            )
                local att_obj = detected_obj[u_key]
                local detected_settings = get_reflex_settings(att_obj, settings, reaction)

                if not att_obj then
                    att_obj = CopLogicBase._create_detected_attention_object_data(
                            t,
                            data.unit,
                            u_key,
                            attention_info,
                            detected_settings
                    )

                    detected_obj[u_key] = att_obj
                end

                local was_identified = att_obj.identified
                local was_verified = att_obj.verified
                local previous_reaction = att_obj.reaction
                local previous_settings = att_obj.settings
                local changed = not was_identified
                        or not was_verified
                        or previous_reaction ~= reaction
                        or previous_settings ~= detected_settings

                att_obj.settings = detected_settings
                att_obj.reaction = reaction

                if detected_settings ~= settings then
                    att_obj._bb_reflex_settings_source = settings
                    att_obj._bb_reflex_settings_override = detected_settings
                else
                    att_obj._bb_reflex_settings_source = nil
                    att_obj._bb_reflex_settings_override = nil
                end

                local target_pos = att_obj.m_pos
                local distance = data.m_pos and target_pos
                        and mvec3_dis(data.m_pos, target_pos)
                        or mvec3_dis(my_pos, attention_pos)

                att_obj.notice_progress = nil
                att_obj.prev_notice_chk_t = nil
                att_obj.identified = true
                att_obj.identified_t = was_identified and att_obj.identified_t or t
                att_obj.reaction = reaction
                att_obj.verified = true
                att_obj.verified_t = t
                att_obj.release_t = nil
                att_obj.nearly_visible = nil
                att_obj.vis_ray = nil
                att_obj.dis = distance
                att_obj.verified_dis = distance
                att_obj.next_verify_t = t + (settings.verification_interval or REFLEX_DETECTION_DELAY)

                if att_obj.m_head_pos then
                    mvec3_set(att_obj.m_head_pos, attention_pos)
                else
                    att_obj.m_head_pos = mvec3_copy(attention_pos)
                end

                if att_obj.verified_pos then
                    mvec3_set(att_obj.verified_pos, attention_pos)
                else
                    att_obj.verified_pos = mvec3_copy(attention_pos)
                end

                if att_obj.last_verified_pos then
                    mvec3_set(att_obj.last_verified_pos, attention_pos)
                else
                    att_obj.last_verified_pos = mvec3_copy(attention_pos)
                end

                if is_focus then
                    att_obj._bb_reflex_next_focus_verify_t = t + REFLEX_DETECTION_DELAY
                end

                if not was_identified then
                    local logic = data.logic
                    if logic and logic.on_attention_obj_identified then
                        logic.on_attention_obj_identified(data, u_key, att_obj)
                    end

                    local notice_clbk = detected_settings.notice_clbk
                    if notice_clbk then
                        notice_clbk(data.unit, true)
                    end
                end

                return changed
            end

            local function update_reflex_detection(data, min_reaction, max_reaction, t)
                local unit = data.unit

                if not BB:get("reflex", false) then
                    local changed = false

                    if data._bb_reflex_active then
                        changed = clear_reflex_state(data)
                    end

                    return false, changed
                end

                if not alive(unit) or not is_reflex_observer(data, unit) then
                    return false, false
                end

                local next_scan_t = data._bb_reflex_next_scan_t

                if next_scan_t and t < next_scan_t then
                    return true, false
                end

                local unit_mov = unit:movement()
                local my_tracker = unit_mov:nav_tracker()
                if not my_tracker then
                    return false, false
                end

                data._bb_reflex_active = true
                data._bb_reflex_next_scan_t = t + REFLEX_DETECTION_DELAY

                if max_reaction and max_reaction < REACT_COMBAT then
                    return true, false
                end

                local gstate = managers.groupai:state()

                local my_key = data.key
                local detected_obj = data.detected_attention_objects or {}
                data.detected_attention_objects = detected_obj

                local my_pos = unit_mov:m_head_pos()
                local my_data = data.internal_data
                local my_access = data.SO_access
                local my_team = data.team
                local slotmask = data.visibility_slotmask
                local focus_key = data.attention_obj and data.attention_obj.u_key
                local chk_vis_func = my_tracker.check_visibility
                local all_attention_objects = gstate:get_AI_attention_objects_by_filter(
                        data.SO_access_str
                )
                local state_changed = false

                if not all_attention_objects then
                    return true, false
                end

                for u_key, attention_info in pairs(all_attention_objects) do
                    if u_key ~= my_key then
                        local att_obj = detected_obj[u_key]
                        local is_focus = u_key == focus_key

                        if is_reflex_candidate(att_obj, u_key, focus_key, t) then
                            local att_tracker = attention_info.nav_tracker
                            local nav_visible = not att_tracker
                                    or chk_vis_func(my_tracker, att_tracker)

                            if nav_visible then
                                local att_handler = attention_info.handler
                                if att_handler
                                        and att_handler.get_attention
                                        and att_handler.get_detection_m_pos
                                then
                                    local settings = att_handler:get_attention(
                                            my_access,
                                            min_reaction,
                                            max_reaction,
                                            my_team
                                    )
                                    local reaction = settings
                                            and get_reflex_reaction(
                                                    settings,
                                                    attention_info,
                                                    my_team,
                                                    max_reaction
                                            )

                                    if reaction and reaction >= REACT_COMBAT then
                                        local attention_pos = att_handler:get_detection_m_pos()

                                        if attention_pos
                                                and is_reflex_in_range(
                                                        my_data,
                                                        settings,
                                                        my_pos,
                                                        attention_pos
                                                )
                                        then
                                            local vis_ray = World:raycast(
                                                    "ray",
                                                    my_pos,
                                                    attention_pos,
                                                    "slot_mask",
                                                    slotmask,
                                                    "ray_type",
                                                    "ai_vision"
                                            )
                                            local visible = not vis_ray
                                                    or vis_ray.unit and vis_ray.unit:key() == u_key

                                            if visible then
                                                if set_reflex_verified(
                                                        data,
                                                        detected_obj,
                                                        u_key,
                                                        attention_info,
                                                        settings,
                                                        reaction,
                                                        attention_pos,
                                                        my_pos,
                                                        t,
                                                        is_focus
                                                ) then
                                                    state_changed = true
                                                end
                                            else
                                                if set_reflex_unverified(
                                                        att_obj,
                                                        vis_ray,
                                                        t,
                                                        is_focus
                                                ) then
                                                    state_changed = true
                                                end
                                            end
                                        elseif att_obj then
                                            if set_reflex_unverified(att_obj, nil, t, is_focus) then
                                                state_changed = true
                                            end
                                        end
                                    end
                                end
                            elseif att_obj
                                    and type(att_obj.reaction) == "number"
                                    and att_obj.reaction >= REACT_COMBAT
                            then
                                if set_reflex_unverified(att_obj, nil, t, is_focus) then
                                    state_changed = true
                                end
                            end
                        end
                    end
                end

                return true, state_changed
            end

            local update_reflex_task

            local function cancel_reflex_task(my_data)
                local task_key = my_data._bb_reflex_task_key
                if task_key then
                    CopLogicBase.chk_unqueue_task(my_data, task_key)
                end

                my_data._bb_reflex_task_key = nil
                my_data._bb_reflex_min_reaction = nil
                my_data._bb_reflex_max_reaction = nil
            end

            local function queue_reflex_task(data, my_data, execute_t)
                local task_key = my_data._bb_reflex_task_key

                if my_data.queued_tasks and my_data.queued_tasks[task_key] then
                    return
                end

                CopLogicBase.queue_task(
                        my_data,
                        task_key,
                        update_reflex_task,
                        data,
                        execute_t
                )
            end

            local function ensure_reflex_task(data, my_data, min_reaction, max_reaction)
                if not my_data._bb_reflex_task_key then
                    my_data._bb_reflex_task_key = "BB_ReflexDetection"
                            .. tostring(data.key)
                end

                my_data._bb_reflex_min_reaction = min_reaction
                if not data.cool then
                    my_data._bb_reflex_max_reaction = max_reaction
                end

                queue_reflex_task(
                        data,
                        my_data,
                        data._bb_reflex_next_scan_t
                )
            end

            update_reflex_task = function(data)
                local my_data = data.internal_data
                local t = game_time()
                local max_reaction = data.cool
                        and REACT_SURPRISED
                        or my_data._bb_reflex_max_reaction
                local active, state_changed = update_reflex_detection(
                        data,
                        my_data._bb_reflex_min_reaction,
                        max_reaction,
                        t
                )

                if data.internal_data ~= my_data then
                    return
                end

                if state_changed then
                    request_team_ai_detection_update(data, t)
                end

                if not active then
                    cancel_reflex_task(my_data)
                    return
                end

                queue_reflex_task(
                        data,
                        my_data,
                        data._bb_reflex_next_scan_t
                )
            end

            install_method_patch(
                    CopLogicBase,
                    "_upd_attention_obj_detection",
                    function(original, data, min_reaction, max_reaction, ...)
                local t = data.t
                local my_data = data.internal_data
                local reflex_active = update_reflex_detection(
                        data,
                        min_reaction,
                        max_reaction,
                        t
                )
                local delay = original(data, min_reaction, max_reaction, ...)

                if data.internal_data == my_data then
                    if reflex_active then
                        ensure_reflex_task(
                                data,
                                my_data,
                                min_reaction,
                                max_reaction
                        )
                    else
                        cancel_reflex_task(my_data)
                    end
                end

                return delay
            end)

            local function intimidation_multiplier(base, upgrade)
                local value = base:upgrade_value("player", upgrade)
                return type(value) == "number" and value > 0 and value < math.huge and value or 1
            end

            install_method_patch(
                    CopLogicBase,
                    "_evaluate_reason_to_surrender",
                    function(original, data, my_data, aggressor_unit, ...)
                local hold_chance = original(data, my_data, aggressor_unit, ...)
                if type(hold_chance) ~= "number" or hold_chance <= 0 or hold_chance >= 1
                        or not is_team_ai(aggressor_unit)
                then
                    return hold_chance
                end

                local base = aggressor_unit:base()
                if not base or base.is_local_player or base.is_husk_player
                        or type(base.upgrade_value) ~= "function"
                then
                    return hold_chance
                end

                local enabled = base:upgrade_value("player", "intimidate_enemies")
                if not enabled or enabled == 0 then
                    return hold_chance
                end

                local multiplier = intimidation_multiplier(base, "empowered_intimidation_mul")
                        * intimidation_multiplier(base, "intimidation_multiplier")
                return hold_chance ^ multiplier
            end)
        end
    end

installers["lib/units/enemies/cop/logics/coplogicidle"] = function()
        if Network:is_server() then
            install_method_patch(
                    CopLogicIdle,
                    "on_intimidated",
                    function(original, data, amount, aggressor_unit, ...)
                local aggressor_key = alive(aggressor_unit) and aggressor_unit:key()
                local surrender = original(data, amount, aggressor_unit, ...)
                local unit = data.unit
                if alive(unit) then
                    local u_key = unit:key()

                    BB:on_intimidation_result(u_key, surrender and true or false, aggressor_key)

                    if surrender then
                        BB:clear_cop_state(u_key)
                    end

                    BB:add_cop_to_intimidation_list(u_key, unit, surrender)
                end
                return surrender
            end)

            install_method_patch(
                    CopLogicIdle,
                    "_get_priority_attention",
                    function(original, data, attention_objects, reaction_func)
                if data.is_converted then
                    return TeamAILogicIdle._get_priority_attention(data, attention_objects, reaction_func)
                end

                return original(data, attention_objects, reaction_func)
            end)
        end
    end

installers["lib/setups/gamesetup"] = function()
    Hooks:PostHook(
            GameSetup,
            "update",
            "BB_GameSetup_update_StatusIcons",
            function(self, t, dt, ...)
                BB.CoopSystem.update(game_time())
                StatusIcons:update(t, dt)
                DebugOverlay:update(t, dt)
            end
    )

    Hooks:PreHook(
            GameSetup,
            "gather_packages_to_unload",
            "BB_GameSetup_gatherPackagesToUnload_ReleaseResources",
            function(self, ...)
                BB:reset_level_state()
                RuntimeSettings:release_concussion_resource()
            end
    )
end

installers["lib/managers/mission/elementmissionend"] = function()
        if Network:is_server() then
            install_method_patch(
                    ElementMissionEnd,
                    "on_executed",
                    function(original, self, instigator)
                local is_offline = Global.game_settings.single_player

                if is_offline
                        and self._values.enabled
                        and self._values.state == "success"
                        and managers.platform:presence() == "Playing"
                then
                    local session = managers.network:session()
                    local num_winners = session:amount_of_alive_players()
                            + managers.groupai:state():amount_of_winning_ai_criminals()

                    session:send_to_peers("mission_ended", true, num_winners)
                    game_state_machine:change_state_by_name("victoryscreen", {
                        num_winners = num_winners,
                        personal_win = alive(managers.player:player_unit()),
                    })

                    ElementMissionEnd.super.on_executed(self, instigator)
                else
                    return original(self, instigator)
                end
            end)
        end
    end

installers["lib/units/player_team/teamaibrain"] = function()
        if Network:is_server() then
            Hooks:PostHook(
                    TeamAIBrain,
                    "post_init",
                    "BB_TeamAIBrain_postInit_MaskUpExplosions",
                    listen_for_mask_up_explosions
            )

            Hooks:PostHook(
                    TeamAIBrain,
                    "on_cop_neutralized",
                    "BB_TeamAIBrain_onCopNeutralized_RefreshDetection",
                    function(self, cop_key)
                        BB.CoopSystem.remove_target(cop_key)
                    end
            )

            install_method_patch(
                    TeamAILogicDisabled,
                    "_register_revive_SO",
                    function(original, data, my_data, rescue_type, ...)
                if data and data.name == "surrender" then
                    rescue_type = "untie"
                end

                return original(data, my_data, rescue_type, ...)
            end)

            install_method_patch(
                    TeamAIBrain,
                    "on_long_dis_interacted",
                    function(original, self, amount, other_unit, secondary, ...)
                local previous_objective = self:objective()
                local movement = self._unit:movement()
                local is_rescue = not secondary and movement:carrying_bag()
                        and RescueCoordinator.target_needs_help(other_unit)
                HoldPosition:begin_long_distance_interaction(self._unit, other_unit, secondary)

                local results = pcall_with_rescue_bag_check(
                        movement, is_rescue, original, self, amount, other_unit, secondary, ...
                )

                HoldPosition:end_long_distance_interaction(self._unit)

                if not results[1] then
                    error(results[2], 0)
                end

                ProactiveAttack:on_long_distance_interacted(
                        self._unit,
                        other_unit,
                        secondary,
                        previous_objective
                )

                return unpack(results, 2, results.n)
            end)

            Hooks:PostHook(TeamAIBrain, "_reset_logic_data", "BB_TeamAIBrain_resetLogicData_AddTurretMask", function(self)
                if self._logic_data and self._logic_data.enemy_slotmask then
                    local turrets_mask = managers.slot:get_mask("sentry_gun")
                    self._logic_data.enemy_slotmask = self._logic_data.enemy_slotmask + turrets_mask
                end
            end)
        end
    end

installers["lib/units/equipment/sentry_gun/sentrygunbase"] = function()
    Hooks:PostHook(
            SentryGunBase,
            "activate_as_module",
            "BB_SentryGunBase_FixTurretTargeting",
            function(self)
                self._unit:movement():set_team(self._unit:movement():team())
            end)
end

BB._hook_installers = installers
