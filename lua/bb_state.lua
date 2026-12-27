local BB = _G.BB

local CONSTANTS = BB.CONSTANTS
local Utils = BB.Utils
local UnitOps = BB.UnitOps

local bb_log = Utils.log
local game_time = Utils.game_time

BB._path = ModPath
BB._data_path = SavePath .. "bb_data.txt"
BB._data = BB._data or {}
BB.cops_to_intimidate = BB.cops_to_intimidate or {}
BB.grace_period = BB.grace_period or CONSTANTS.GRACE_PERIOD
BB.dom_failures = BB.dom_failures or {}
BB.dom_blacklist = BB.dom_blacklist or {}
BB.dom_pending = BB.dom_pending or {}

for u_key, pending in pairs(BB.dom_pending) do
    if type(pending) ~= "table" or pending.aggressor_key == nil then
        BB.dom_pending[u_key] = nil
    end
end

local function clear_table(value)
    if type(value) ~= "table" then
        return {}
    end

    for key in pairs(value) do
        value[key] = nil
    end

    return value
end

function BB:reset_level_state()
    self.cops_to_intimidate = clear_table(self.cops_to_intimidate)
    self.dom_failures = clear_table(self.dom_failures)
    self.dom_blacklist = clear_table(self.dom_blacklist)
    self.dom_pending = clear_table(self.dom_pending)

    self.HoldPosition:reset_level_state()
    self.MarkingSystem.reset_level_state()
    self.CoopSystem.reset_level_state()
    self.RescueCoordinator.reset_level_state()
    self.ProactiveAttack:reset_level_state()
    self.DebugOverlay:reset_level_state()
    self.StatusIcons:reset_level_state()
    self.CacheManager.reset_all_instances()
    self.CoopCacheManager._next_cleanup_t = 0

    return true
end

function BB:Save()
    local ok, encoded = pcall(json.encode, self._data)
    if not ok then
        bb_log("Failed to encode save data", "ERROR")
        return
    end

    local file = io.open(self._data_path, "w")
    if file then
        file:write(encoded)
        file:close()
    else
        bb_log("Failed to open save file", "ERROR")
    end
end

function BB:Load()
    local file = io.open(self._data_path, "r")
    if not file then
        bb_log("No save file found, using defaults")
        return
    end

    local raw = file:read("*all")
    file:close()

    if not raw or raw == "" then
        bb_log("Save file is empty")
        return
    end

    local ok, decoded = pcall(json.decode, raw)
    if ok and type(decoded) == "table" then
        self._data = decoded
        bb_log("Data loaded")
    else
        bb_log("Failed to decode save data", "ERROR")
    end
end

function BB:get(key, default)
    local v = self._data[key]
    return v ~= nil and v or default
end

function BB:is_blacklisted_cop(u_key)
    return u_key and self.dom_blacklist[tostring(u_key)] == true
end

function BB:clear_cop_state(u_key)
    if not u_key then
        return
    end

    u_key = tostring(u_key)

    self.cops_to_intimidate[u_key] = nil
    self.dom_failures[u_key] = nil
    self.dom_blacklist[u_key] = nil
    self.dom_pending[u_key] = nil
end

function BB:on_intimidation_attempt(u_key, aggressor_key)
    if not u_key or not aggressor_key or self:is_blacklisted_cop(u_key) then
        return
    end

    local attempt = {
        aggressor_key = tostring(aggressor_key),
    }

    self.dom_pending[tostring(u_key)] = attempt

    return attempt
end

function BB:clear_intimidation_attempt(u_key, attempt)
    if not u_key or type(attempt) ~= "table" then
        return false
    end

    u_key = tostring(u_key)

    if self.dom_pending[u_key] ~= attempt then
        return false
    end

    self.dom_pending[u_key] = nil

    return true
end

function BB:on_intimidation_result(u_key, success, aggressor_key)
    if not u_key or not aggressor_key then
        return false
    end

    u_key = tostring(u_key)

    local pending = self.dom_pending[u_key]
    if type(pending) ~= "table" or pending.aggressor_key ~= tostring(aggressor_key) then
        return false
    end

    self.dom_pending[u_key] = nil

    if success then
        self.dom_failures[u_key] = nil
        self.dom_blacklist[u_key] = nil
        return true
    end

    local rec = self.dom_failures[u_key] or { attempts = 0 }
    rec.attempts = (rec.attempts or 0) + 1
    rec.last_t = game_time()
    self.dom_failures[u_key] = rec

    if rec.attempts >= CONSTANTS.INTIMIDATE_MAX_ATTEMPTS then
        self.dom_blacklist[u_key] = true
        self.cops_to_intimidate[u_key] = nil
    end

    return true
end

local function stop_attacking_cop(unit, target_key)
    local brain = alive(unit) and unit:brain()
    local data = brain and brain._logic_data
    if not data then
        return
    end

    local focus_key = UnitOps.attention_key(data.attention_obj)
    if tostring(focus_key) == target_key then
        CopLogicBase._set_attention_obj(data, nil, nil)
    end

    if tostring(data._last_target_u_key) == target_key then
        data._last_target_u_key = nil
        data._last_target_t = nil
        data._target_lock_until = nil
    end

    local movement = unit:movement()
    local aim = movement and movement:attention()
    local aim_key = UnitOps.attention_key(aim)
    local my_data = data.internal_data
    if aim and aim.pos and my_data and aim.pos == my_data._bb_aim_attention_pos then
        aim_key = my_data._bb_aim_attention_key
    end

    local cached_match = my_data and (tostring(my_data._bb_aim_attention_key) == target_key
            or tostring(my_data.attention_unit) == target_key)
    local stop_fire = tostring(aim_key or focus_key) == target_key or not aim and cached_match
    if stop_fire and movement then
        movement:set_allow_fire(false)
        CopLogicBase._reset_attention(data)
    end

    if my_data and stop_fire then
        my_data.firing = nil
        my_data.firing_on_client = nil
    end
    if my_data and (stop_fire or cached_match) then
        my_data.attention_unit = not stop_fire and aim and (aim.pos or aim_key) or nil
        UnitOps.clear_aim_cache(my_data)
    end
end

function BB:add_cop_to_intimidation_list(unit_key, cop, surrendered)
    if not unit_key or self:is_blacklisted_cop(unit_key) then
        return
    end

    local t = game_time()
    unit_key = tostring(unit_key)
    self.cops_to_intimidate[unit_key] = t

    if not Network:is_server()
            or (cop and not surrendered and not self.IntimidationSystem.is_attack_protected(cop, t))
    then
        return
    end

    self.CoopSystem.remove_target(unit_key)
    local gstate = managers.groupai and managers.groupai:state()
    if not gstate then
        return
    end

    for _, sighting in pairs(gstate._ai_criminals or {}) do
        if sighting and sighting.unit then
            stop_attacking_cop(sighting.unit, unit_key)
        end
    end

    for _, unit in pairs(gstate._converted_police or {}) do
        stop_attacking_cop(unit, unit_key)
    end
end

BB:Load()
