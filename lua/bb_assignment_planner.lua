local BB = _G.BB

local Hungarian = BB.Hungarian

local AssignmentPlanner = {}

local URGENCY_BAND = 1000000
local PRIMARY_BAND = 200000
local PREFERRED_FOCUS_BAND = 175000
local PREVIOUS_TARGET_BONUS = 25000
local MAX_EDGE_SCORE = 99999
local MAX_BASE_UTILITY = 3 * URGENCY_BAND + PRIMARY_BAND + PREVIOUS_TARGET_BONUS + MAX_EDGE_SCORE
local FORBIDDEN_COST = 1000000000000

local function _clamp(value, low, high)
    return math.min(math.max(value, low), high)
end

local function _copy_owner_sets(source)
    local result = {}
    for target_key, owners in pairs(source or {}) do
        result[target_key] = {}
        for bot_key, owns in pairs(owners) do
            if owns then
                result[target_key][bot_key] = true
            end
        end
    end
    return result
end

local function _sorted_targets(targets)
    local sorted = {}
    for _, target in ipairs(targets or {}) do
        table.insert(sorted, target)
    end

    table.sort(sorted, function(a, b)
        local a_urgency = a.urgency or 1
        local b_urgency = b.urgency or 1
        if a_urgency ~= b_urgency then
            return a_urgency > b_urgency
        end

        local a_score = a.max_score or 0
        local b_score = b.max_score or 0
        if a_score ~= b_score then
            return a_score > b_score
        end

        return tostring(a.key) < tostring(b.key)
    end)

    return sorted
end

function AssignmentPlanner.focus_for(urgency, durable, active_count)
    if urgency >= 3 then
        return "urgent"
    elseif durable and active_count >= 3 then
        return "durable"
    end
end

local function _slot_factor(focus, slot_index, preferred)
    if slot_index <= 1 then
        return 1
    end

    if preferred and slot_index == 2 then
        if focus == "urgent" then
            return 0.85
        elseif focus == "durable" then
            return 0.65
        end
    end

    return 0.35 * math.pow(0.5, math.max(slot_index - 2, 0))
end

local function _build_jobs(targets, n_workers, initial_load)
    local jobs = {}
    for _, target in ipairs(targets) do
        local key = tostring(target.key)
        local load = initial_load[key] or 0
        if load == 0 then
            table.insert(jobs, { target_key = key, slot = 1 })
        end
        if load < 2 and target.focus then
            table.insert(jobs, { target_key = key, slot = 2, focus = target.focus })
        end
    end

    local dummy = { dummy = true }
    for _ = 1, n_workers do
        table.insert(jobs, dummy)
    end
    return jobs
end

local function _edge_utility(edge, target_key, slot, focus, previous_target, urgent_coverage_bonus)
    local urgency = _clamp(tonumber(edge.urgency) or 1, 1, 3)
    local score = _clamp(tonumber(edge.coop_score or edge.score) or 0, 0, MAX_EDGE_SCORE)
    local preferred = slot == 2 and focus ~= nil
    local previous_bonus = previous_target and tostring(previous_target) == target_key
            and PREVIOUS_TARGET_BONUS or 0

    local priority = 0
    if slot == 1 then
        priority = urgency * URGENCY_BAND + PRIMARY_BAND
        if urgency == 3 then
            priority = priority + urgent_coverage_bonus
        end
    elseif preferred then
        priority = urgency * URGENCY_BAND + PREFERRED_FOCUS_BAND
    end

    return priority + previous_bonus + score * _slot_factor(focus, slot, preferred)
end

local function _solve_jobs(bots, edges, previous_by_bot, jobs)
    local urgent_coverage_bonus = #bots * MAX_BASE_UTILITY + 1
    local max_utility = 0
    local utilities = {}

    for i, bot in ipairs(bots) do
        utilities[i] = {}
        local bot_key = tostring(bot.key)
        local bot_edges = edges[bot_key] or {}

        for j, job in ipairs(jobs) do
            local utility = 0
            if not job.dummy then
                local edge = bot_edges[job.target_key]
                if edge then
                    utility = _edge_utility(edge, job.target_key, job.slot, job.focus,
                            previous_by_bot[bot_key], urgent_coverage_bonus)
                else
                    utility = false
                end
            end

            utilities[i][j] = utility
            if utility and utility > max_utility then
                max_utility = utility
            end
        end
    end

    for i = 1, #bots do
        local row = utilities[i]
        for j = 1, #jobs do
            local utility = row[j]
            row[j] = utility == false and FORBIDDEN_COST or max_utility - utility
        end
    end

    return Hungarian.solve(utilities, #bots, #jobs)
end

function AssignmentPlanner.utility_for_load(edge, target_key, current_load, focus, previous_target)
    local slot = math.max((current_load or 0) + 1, 1)
    return _edge_utility(edge, tostring(target_key), slot, focus, previous_target, MAX_BASE_UTILITY + 1)
end

local function _select_extra_target(targets, edges, load, previous)
    local best, best_utility
    for _, target in ipairs(targets) do
        local key = tostring(target.key)
        local edge = edges[key]
        if edge then
            local utility = AssignmentPlanner.utility_for_load(edge, key, load[key], target.focus, previous)
            if not best or utility > best_utility or utility == best_utility and key < best then
                best, best_utility = key, utility
            end
        end
    end
    return best
end

function AssignmentPlanner.solve(params)
    params = params or {}

    local bots = params.bots or {}
    local edges = params.edges or {}
    local targets = _sorted_targets(params.targets or {})
    local previous_by_bot = params.previous_by_bot or {}
    local fixed_by_bot = params.fixed_by_bot or {}
    local owners_by_target = _copy_owner_sets(params.fixed_owners_by_target)
    local target_load = {}
    local by_bot = {}

    for target_key, owners in pairs(owners_by_target) do
        local load = 0
        for _ in pairs(owners) do
            load = load + 1
        end
        target_load[target_key] = load
    end

    local function assign(bot_key, target_key)
        by_bot[bot_key] = target_key
        owners_by_target[target_key] = owners_by_target[target_key] or {}
        if not owners_by_target[target_key][bot_key] then
            owners_by_target[target_key][bot_key] = true
            target_load[target_key] = (target_load[target_key] or 0) + 1
        end
    end

    for bot_key, target_key in pairs(fixed_by_bot) do
        assign(tostring(bot_key), tostring(target_key))
    end

    local jobs = _build_jobs(targets, #bots, target_load)
    local assignment = _solve_jobs(bots, edges, previous_by_bot, jobs)
    for bot_index, job_index in pairs(assignment) do
        local bot_key = tostring(bots[bot_index].key)
        local job = jobs[job_index]
        if job and not job.dummy and edges[bot_key] and edges[bot_key][job.target_key] then
            assign(bot_key, job.target_key)
        end
    end

    for _, bot in ipairs(bots) do
        local key = tostring(bot.key)
        if not by_bot[key] and edges[key] then
            local target = _select_extra_target(targets, edges[key], target_load, previous_by_bot[key])
            if target then
                assign(key, target)
            end
        end
    end

    return {
        by_bot = by_bot,
        owners_by_target = owners_by_target,
        target_load = target_load,
    }
end

BB.AssignmentPlanner = AssignmentPlanner
return AssignmentPlanner
