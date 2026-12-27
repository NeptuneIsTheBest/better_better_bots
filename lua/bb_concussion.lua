local BB = _G.BB
local CONSTANTS = BB.CONSTANTS
local EnemyClassifier = BB.EnemyClassifier
local UnitOps = BB.UnitOps
local CoopCacheManager = BB.CoopCacheManager
local Clustering = BB.Clustering

local are_units_foes = UnitOps.are_foes
local safe_say = UnitOps.say
local play_net_redirect = UnitOps.play_redirect
local is_surrendering = UnitOps.is_surrendering

local ConcussionSystem = {}
local CONCUSSION_PROJECTILE_ENTRY = "concussion"

local function get_conc_area_key(pos)
    local grid_size = CONSTANTS.CONC_AREA_RADIUS or 1500
    local gx = math.floor(mvector3.x(pos) / grid_size)
    local gy = math.floor(mvector3.y(pos) / grid_size)
    local gz = math.floor(mvector3.z(pos) / grid_size)
    return string.format("conc_%d_%d_%d", gx, gy, gz)
end

local function get_player_offsets(from_pos)
    local offsets = {}
    for _, player in pairs(managers.groupai:state():all_player_criminals()) do
        local pos = UnitOps.head_pos(player.unit)
        if pos then
            offsets[#offsets + 1] = pos - from_pos
        end
    end
    return offsets
end

local function get_throw_candidate(from_pos, center, player_offsets)
    if not center then
        return
    end

    local offset = center - from_pos
    local distance_sq = mvector3.length_sq(offset)
    if distance_sq <= 0 then
        return
    end

    local area_key = get_conc_area_key(center)
    if CoopCacheManager.conc_area_cooldown:has(area_key) then
        return
    end

    for _, player_offset in ipairs(player_offsets) do
        if mvector3.distance_sq(player_offset, offset) < CONSTANTS.CONC_PLAYER_SAFE_RADIUS ^ 2 then
            return
        end

        local dot = mvector3.dot(player_offset, offset)
        if dot > 0 then
            local along_sq = dot * dot / distance_sq
            local perpendicular_sq = mvector3.length_sq(player_offset) - along_sq
            if along_sq <= CONSTANTS.CONC_DISTANCE ^ 2
                    and perpendicular_sq <= CONSTANTS.CONC_PLAYER_PATH_RADIUS ^ 2
            then
                return
            end
        end
    end

    return offset, area_key
end

function ConcussionSystem.throw(data, criminal)
    if not (Network:is_server() and alive(criminal) and BB:get("conc", false)) then
        return false
    end

    local conc_tweak = tweak_data.blackmarket.projectiles[CONCUSSION_PROJECTILE_ENTRY]
    local dyn_resource = managers.dyn_resource
    local resource_type = Idstring("unit")
    local package_name = dyn_resource.DYN_RESOURCES_PACKAGE

    local resources_ready = dyn_resource:is_resource_ready(
            resource_type,
            Idstring(conc_tweak.unit),
            package_name
    ) and dyn_resource:is_resource_ready(
            resource_type,
            Idstring(conc_tweak.sprint_unit),
            package_name
    )
    if not resources_ready then
        return false
    end

    local crim_mov = criminal:movement()
    if not crim_mov then
        return false
    end

    local from_pos = crim_mov:m_head_pos()
    if not from_pos then
        return false
    end
    local look_vec = crim_mov:m_rot():y()

    local close_enemies = 0
    local shield_count = 0
    local special_count = 0
    local enemy_cluster = {}

    for _, u_char in pairs(data.detected_attention_objects or {}) do
        if u_char.identified
                and u_char.verified
                and u_char.m_head_pos
                and u_char.verified_dis
                and u_char.verified_dis <= CONSTANTS.CONC_DISTANCE
        then
            local unit = u_char.unit
            if alive(unit) and are_units_foes(criminal, unit) then
                local is_turret = EnemyClassifier.is_turret(unit)
                local is_dozer = EnemyClassifier.is_dozer(unit)

                if not (u_char.is_converted or is_surrendering(unit))
                        and not is_dozer
                        and not is_turret
                then
                    local vec = u_char.m_head_pos - from_pos
                    if mvector3.angle(vec, look_vec) <= CONSTANTS.CONC_ANGLE then
                        close_enemies = close_enemies + 1

                        if EnemyClassifier.is_shield(unit, u_char) then
                            shield_count = shield_count + 1
                        end

                        if EnemyClassifier.is_special(unit, u_char) then
                            special_count = special_count + 1
                        end

                        table.insert(enemy_cluster, u_char)
                    end
                end
            end
        end
    end

    local min_enemies = CONSTANTS.CONC_MIN_ENEMIES
    local min_shields = CONSTANTS.CONC_MIN_SHIELDS
    local special_threshold = CONSTANTS.CONC_SPECIAL_THRESHOLD
    local special_min_enemies = CONSTANTS.CONC_SPECIAL_MIN_ENEMIES

    local should_throw = (close_enemies >= min_enemies)
            or (shield_count >= min_shields)
            or (special_count >= special_threshold and close_enemies >= special_min_enemies)

    if not should_throw then
        return false
    end

    local min_points = math.max(2, CONSTANTS.DBSCAN_MIN_POINTS)
    local clusters = Clustering.dbscan(enemy_cluster, CONSTANTS.CLUSTER_DISTANCE, min_points)
    if #clusters == 0 then
        return false
    end

    local player_offsets = get_player_offsets(from_pos)
    local best_direction, best_area_key
    local best_value, best_size = 0, 0

    for _, indices in ipairs(clusters) do
        if #indices >= min_points then
            local center = Clustering.calculate_centroid(enemy_cluster, indices)
            local direction, area_key = get_throw_candidate(from_pos, center, player_offsets)
            if direction then
                local value = Clustering.evaluate_value(enemy_cluster, indices)
                if value > best_value or (value == best_value and #indices > best_size) then
                    best_value, best_size = value, #indices
                    best_direction, best_area_key = direction, area_key
                end
            end
        end
    end

    if best_value <= 0 or not (managers.network and managers.network:session()) then
        return false
    end

    mvector3.normalize(best_direction)
    local cc_unit = ProjectileBase.throw_projectile_npc(
            CONCUSSION_PROJECTILE_ENTRY,
            from_pos,
            best_direction,
            criminal
    )

    if alive(cc_unit) then
        play_net_redirect(criminal, "throw_grenade")
        safe_say(criminal, "g43", true, true)
        CoopCacheManager.conc_area_cooldown:set(best_area_key, true)
        return true
    end

    return false
end

BB.ConcussionSystem = ConcussionSystem
return ConcussionSystem
