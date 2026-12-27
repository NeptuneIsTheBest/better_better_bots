_G.BB = _G.BB or {}
local BB = _G.BB
local required_script = RequiredScript

if not BB._hook_installers then
    local path = ModPath .. "lua/"
    dofile(path .. "bb_constants.lua")
    dofile(path .. "bb_utils.lua")
    dofile(path .. "bb_cache.lua")
    dofile(path .. "bb_enemy_classifier.lua")
    dofile(path .. "bb_combat_helper.lua")
    dofile(path .. "bb_clustering.lua")
    dofile(path .. "bb_threat_assessment.lua")
    dofile(path .. "bb_marking_system.lua")

    dofile(path .. "bb_state.lua")
    dofile(path .. "bb_hold_position.lua")
    dofile(path .. "bb_cover_tactics.lua")
    dofile(path .. "bb_runtime_settings.lua")
    dofile(path .. "bb_hungarian.lua")
    dofile(path .. "bb_assignment_planner.lua")
    dofile(path .. "bb_coop.lua")
    dofile(path .. "bb_rescue_coordination.lua")
    dofile(path .. "bb_proactive_attack.lua")
    dofile(path .. "bb_status_icons.lua")
    dofile(path .. "bb_debug_overlay.lua")
    dofile(path .. "bb_combat_behavior.lua")
    dofile(path .. "bb_concussion.lua")
    dofile(path .. "bb_intimidation_system.lua")

    dofile(path .. "bb_menu.lua")
    dofile(path .. "bb_hooks.lua")
end

local install = BB._hook_installers[required_script]
if install then
    install()
end
