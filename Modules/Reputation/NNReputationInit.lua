if not _G.NN_BOOTSTRAP_ACTIVE or GetStateMapId() ~= -1 then return end

local N = require("NobleNext")
local AIO, prefix = N.AIO, "NN_Reputation"
local H = AIO.AddHandlers(prefix, {})
local sessions = {}
local MAX_ROWS = 1024

-- Only flat, typed input crosses this boundary. Membership, permissions and
-- visibility are resolved by the core, including after any asynchronous read.
local function number(low, high)
    return function(value)
        return type(value) == "number" and value >= low and value <= high and value % 1 == 0
    end
end

local function text(limit, optional)
    return function(value)
        if type(value) ~= "string" or #value > limit * 4 or value:find("[|%c]") then return false end
        if not optional and not value:find("%S") then return false end
        -- Lua 5.2 has no utf8 library. The bridge validates the UTF-8 encoding.
        local _, continuations = value:gsub("[\128-\191]", "")
        return #value - continuations <= limit
    end
end

local function key(s)
    return type(s) == "string" and #s <= 48 and s:match("^[%w_%-]+$")
end

local function guid(s)
    return type(s) == "string" and #s <= 20 and s:match("^[1-9]%d*$")
end

local version = number(0, 9007199254740991)
local common = { targetGuid = guid, org = key, reason = text(240), revision = version, catalogRevision = version }
local read = { self = true, inspect = true, case = true, history = true }
local checks = {
    self = {},
    inspect = { targetGuid = guid, summary = function(v) return v == true end },
    case = { targetGuid = guid, name = text(32) },
    history = { targetGuid = guid, before = version },
    standing = { title = text(80), story = text(240, true), scope = number(0, 3), expires = number(0, 4294967295) },
    member = { role = function(s) return s == "" or key(s) end },
    revoke = {},
    knowledge = { knowledge = number(0, 2), expires = number(0, 4294967295) },
    mask = { masked = number(0, 1), expires = number(0, 4294967295) },
    override = { rating = number(0, 8), expires = number(0, 4294967295) },
    event = { delta = function(n) return n == 1 or n == -1 end },
}

local function valid(req)
    local op = req.op
    local fields = checks[op]
    for k, v in pairs(req) do
        if k ~= "op" and k ~= "requestId" then
            local check = fields[k] or (not read[op] and common[k])
            if not check or not check(v) then return false end
        end
    end
    if op == "case" then return (req.name == nil) ~= (req.targetGuid == nil) end
    if not read[op] then
        for k in pairs(common) do if req[k] == nil then return false end end
    end
    for k in pairs(fields) do
        if req[k] == nil and k ~= "expires" and k ~= "summary" and k ~= "before" and k ~= "story" then return false end
    end
    if op == "standing" then req.story = req.story or "" end
    return true
end

local function send(player, result)
    AIO.Handle(player, prefix, "Result", result)
end

local function fail(player, req, code)
    send(player, { op = req.op, requestId = req.requestId, ok = false, code = code,
        targetGuid = guid(req.targetGuid) and req.targetGuid or nil })
end

local function reply(player, req, result, subscription)
    if type(result) ~= "table" or result.requestId ~= req.requestId or result.op ~= req.op
        or type(result.ok) ~= "boolean" then return fail(player, req, "unavailable") end
    if result.ok == false then return fail(player, req, result.code or "unavailable") end
    if req.targetGuid and result.targetGuid and result.targetGuid ~= req.targetGuid then
        return fail(player, req, "invalid_target")
    end
    result.targetGuid = result.targetGuid or req.targetGuid
    if not read[req.op] then return send(player, result) end
    local rows = result.rows
    if type(rows) ~= "table" or #rows > MAX_ROWS then return fail(player, req, "unavailable") end
    if req.summary then
        -- Only count entries already filtered for this viewer by the core.
        return send(player, { op = req.op, requestId = req.requestId, targetGuid = req.targetGuid,
            ok = true, familiarity = math.min(#rows, 2) })
    end
    if subscription then
        local target = req.op == "self" and subscription.viewer or result.targetGuid
        if guid(target) then subscription.views[req.op] = { target = target, start = GetCurrTime() } end
    end

    -- Split large staff catalogs before AIO serialization. One organization is
    -- indivisible, even when it has a long list of roles.
    local starts, weight = {1}, 0
    for i, row in ipairs(rows) do
        local cost = 1 + (row.roles and #row.roles or 0) / 8
        if weight + cost > 32 then
            starts[#starts + 1] = i
            weight = 0
        end
        weight = weight + cost
    end
    if #starts == 1 then return send(player, result) end
    for index, first in ipairs(starts) do
        local part = { part = index, parts = #starts, rows = {} }
        for k, v in pairs(result) do if k ~= "rows" then part[k] = v end end
        for j = first, (starts[index + 1] or (#rows + 1)) - 1 do
            part.rows[#part.rows + 1] = rows[j]
        end
        send(player, part)
    end
end

local function finish(state, id, entry, result)
    if state.pending[id] ~= entry then return end
    state.pending[id] = nil
    state.count = state.count - 1
    local current = GetPlayerByGUID(state.guid)
    if not current or sessions[current:GetAccountId()] ~= state then return end
    -- A late reply for an old target must not replace the current subscription.
    local op = entry.req.op
    local latest = state.latest[op] == id
    if latest then state.latest[op], state.views[op] = nil, nil end
    reply(current, entry.req, result, latest and state)
end

local function clear(_, player)
    local account = player:GetAccountId()
    local state = sessions[account]
    sessions[account] = nil
    if not state then return end
    for _, entry in pairs(state.pending) do
        if entry.token then pcall(RpsReputationCancel, entry.token) end
    end
    state.pending = {}
end
RegisterPlayerEvent(3, clear)
RegisterPlayerEvent(4, clear)

function H.Request(player, req)
    if type(req) ~= "table" or not checks[req.op] or type(req.requestId) ~= "string"
        or #req.requestId > 64 or not req.requestId:match("^[%w_:%-]+$") then return end
    local account, id, viewer = player:GetAccountId(), req.requestId, tostring(player:GetGUIDLow())
    local state = sessions[account]
    if state and state.viewer ~= viewer then
        clear(nil, player)
        state = nil
    end
    if not state then
        state = { pending = {}, count = 0, guid = player:GetGUID(), viewer = viewer, latest = {}, views = {} }
        sessions[account] = state
    end
    if not state.start or GetTimeDiff(state.start) >= 1000 then
        state.start, state.requests = GetCurrTime(), 0
    end
    state.requests = state.requests + 1
    if state.requests > 8 then
        if state.requests == 9 then fail(player, req, "rate_limit") end
        return
    end
    if not valid(req) then return fail(player, req, "invalid") end
    if state.pending[id] then
        local prior = state.pending[id].req
        for k, v in pairs(prior) do if req[k] ~= v then return fail(player, req, "request_conflict") end end
        for k, v in pairs(req) do if prior[k] ~= v then return fail(player, req, "request_conflict") end end
        return
    end
    if state.count >= 4 then return fail(player, req, "rate_limit") end
    if not RpsReputationRequest or not RpsReputationCancel then return fail(player, req, "unavailable") end
    local entry = { req = req, start = GetCurrTime() }
    local command = req
    if req.summary then
        -- A hover must never replace a live inspection subscription.
        command = { op = "inspect", requestId = id, targetGuid = req.targetGuid }
    elseif read[req.op] then
        state.latest[req.op] = id
    end
    state.pending[id] = entry
    state.count = state.count + 1
    local ok, token = pcall(RpsReputationRequest, player, command, function(result)
        finish(state, id, entry, result)
    end)
    if ok and token then
        entry.token = token
    else
        finish(state, id, entry, nil)
    end
end

CreateLuaEvent(function()
    local ok, changes = pcall(RpsReputationPollChanges)
    if not ok or type(changes) ~= "table" then changes = nil end
    for account, state in pairs(sessions) do
        for id, entry in pairs(state.pending) do
            if GetTimeDiff(entry.start) >= 15000 then
                if entry.token then pcall(RpsReputationCancel, entry.token) end
                finish(state, id, entry, nil)
            end
        end
        -- Four slots per viewer at most. Only successful reads renew their lifetime.
        local current
        for op, view in pairs(state.views) do
            if GetTimeDiff(view.start) >= 12000 then
                state.views[op] = nil
            elseif changes and (changes.all or changes[state.viewer] or changes[view.target]) then
                current = current or GetPlayerByGUID(state.guid)
                if current and current:GetAccountId() == account and tostring(current:GetGUIDLow()) == state.viewer then
                    AIO.Handle(current, prefix, "Invalidate", op)
                end
            end
        end
        if state.count == 0 and not next(state.views) and GetTimeDiff(state.start) >= 1000 then
            sessions[account] = nil
        end
    end
end, 1000, 0)

if N.Log then N.Log("Reputation", "NN_Reputation WORLD ready") end
