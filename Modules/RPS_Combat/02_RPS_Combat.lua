-- Work on copies; the runtime must persist a draft before
-- publishing its result. No live Unit mutations, timers, logs or registrations here.
local C = require("Modules.RPS_Combat.00_RPS_Config")
local S = require("Modules.RPS_Combat.01_RPS_Storage")
local M = {}

function M.SpendEnergy(profile, cost)
    if type(profile) ~= "table" then return nil, "invalid_budget" end
    local limit = profile.energySpendLimit == nil and C.MAX_ENERGY_PER_ROUND or profile.energySpendLimit
    if not C.Integer(cost, 0, 1000) or not C.Integer(limit, 0, 1000)
        or not C.Integer(profile.maxEnergy, 0, C.MAX_RESOURCE)
        or not C.Integer(profile.curEnergy, 0, C.MAX_RESOURCE)
        or not C.Integer(profile.energySpentRound, 0, 1000) then return nil, "invalid_budget" end
    if profile.curEnergy < cost then return nil, "insufficient_energy" end
    if cost > 0 and profile.energySpentRound + cost > limit then return nil, "round_budget_exhausted" end
    local draft = S.CopyProfile(profile)
    draft.curEnergy = draft.curEnergy - cost
    draft.energySpentRound = draft.energySpentRound + cost
    return draft
end

local function GainEnergy(draft, amount)
    if not C.Integer(draft.maxEnergy, 0, C.MAX_RESOURCE) or not C.Integer(draft.curEnergy, 0, C.MAX_RESOURCE) then
        return nil, "invalid_energy"
    end
    -- Natural regain stops at the maximum and never trims existing bonus energy.
    local gained = math.max(0, math.min(draft.maxEnergy - draft.curEnergy, amount))
    draft.curEnergy = draft.curEnergy + gained
    return gained
end

function M.ExecuteStatRoll(profile, statKey, useFateDie, rng, fatigueStacks)
    local def = type(statKey) == "string" and C.StatDefs[statKey]
    if not def or def.diceFormula == "none" then return nil, "stat_not_rollable" end
    if type(profile) ~= "table" then return nil, "invalid_profile" end
    local wounds = profile.curWounds
    if wounds == nil and profile.isPlayer == false then wounds = 0 end
    if not C.Integer(profile.curHealth, 0, 1000000)
        or not C.Integer(wounds, 0, 255) then return nil, "invalid_profile" end
    if profile.curHealth == 0 and wounds > 0 then return nil, "incapacitated" end
    if type(useFateDie) ~= "boolean" then return nil, "invalid_fate_choice" end
    local draft, err
    if profile.isPlayer == false and not useFateDie then
        -- NPC profiles have no player round budget. This check spends no energy.
        draft = S.CopyProfile(profile)
    else
        draft, err = M.SpendEnergy(profile, useFateDie and C.FATE_DIE_COST or 0)
    end
    if not draft then return nil, err end
    local fateBonus = useFateDie and C.RollDiceString("1d6", 0, rng).total or 0
    local roll
    if def.diceFormula == "3d6" then
        local modifier = draft.stats and draft.stats[statKey]
        if modifier==nil and draft.isPlayer then modifier=def.defaultValue; draft.stats[statKey]=modifier end
        if modifier == nil then return nil, "missing_stat" end
        roll, err = C.Roll3d6(modifier, fateBonus, fatigueStacks, rng)
        if not roll then return nil, err end
        local gained
        gained, err = GainEnergy(draft, roll.energyGained)
        if gained == nil then return nil, err end
        roll.energyApplied = gained
    else
        local formula = def.diceFormula
        if formula == "weapon" then formula = draft.weaponDice elseif formula == "shield" then formula = draft.blockDice end
        roll, err = C.RollDiceString(formula, fateBonus, rng)
        if not roll then return nil, err end
    end
    return draft, roll
end

-- Every new positive hit ending at zero health adds a wound. Request replay is
-- handled by the operation journal, not by suppressing hits on an already downed unit.
function M.ApplyDamageToUnit(profile, rawDamage, damageType, blockMitigation, rng)
    if type(profile) ~= "table" or not C.Integer(profile.curHealth, 0, C.MAX_RESOURCE)
        or not C.Integer(profile.maxHealth, 1, C.MAX_RESOURCE)
        or not C.Integer(profile.armor, 0, 1000000) or not C.Integer(rawDamage, 0, 1000000)
        or not C.Integer(blockMitigation, 0, 1000000)
        or (damageType ~= "physical" and damageType ~= "magic") then return nil, "invalid_damage" end
    if profile.isPlayer and (not C.Integer(profile.curWounds, 0, 254)
        or not C.Integer(profile.maxWounds, 1, 255)) then return nil, "invalid_wounds" end
    local draft = S.CopyProfile(profile)
    local mitigation = blockMitigation + (damageType == "physical" and draft.armor or 0)
    local damage = math.max(0, rawDamage - mitigation)
    draft.curHealth = math.max(0, draft.curHealth - damage)
    local result = {rawDamage = rawDamage, mitigation = mitigation, damage = damage, woundAdded = false}
    if draft.isPlayer and damage > 0 and draft.curHealth == 0 then
        draft.curWounds = draft.curWounds + 1
        result.woundAdded = true
        if draft.curWounds >= draft.maxWounds then
            local roll = C.Roll3d6(0, 0, 0, rng)
            result.deathRoll = roll
            local total = roll.total
            draft.deathOutcome = total <= 6 and "death" or total <= 12 and "injury" or total <= 17 and "defeated" or "second_wind"
            if draft.deathOutcome == "second_wind" then
                if not C.Integer(draft.maxEnergy, 0, 1000000) then return nil, "invalid_energy" end
                draft.curWounds = draft.curWounds - 1
                draft.curHealth = draft.maxHealth
                draft.curEnergy = math.max(draft.curEnergy, draft.maxEnergy)
            end
            result.deathOutcome = draft.deathOutcome
        end
    end
    return draft, result
end

function M.GetNpcDefense(profile, statKey, rng)
    local modifier = type(profile) == "table" and profile.stats and profile.stats[statKey]
    if not C.Integer(modifier, -1000, 1000) then return nil, "missing_defense_stat" end
    if profile.isStaticThreshold then return modifier end
    local roll = C.Roll3d6(modifier, 0, 0, rng)
    return roll.total, roll
end

-- Equipment hook: return {dice = "1d6", quality = 0|1} for an equipped shield.
-- Deliberately keeps returning nil: Addons/tests/fixtures/rps_combat_foundation.lua
-- (cases.defense) pins the no-shield Block base to 1, and a profile's blockDice is
-- persisted for every unit (default "1d4") with no shield flag, so reading it here
-- would silently turn every Block into a shield die roll. Shield math already lives
-- in 04_RPS_Resolver/07_RPS_Items (equipment sheet block) and is not wired in yet.
function M.ResolveShield(profile) return nil end

-- No shield: 1 + Сопротивление; shield: die + Сопротивление + quality.
-- Armor is not part of this value: ApplyDamageToUnit applies it to the remaining physical damage.
function M.BlockAbsorb(profile, rng)
    local resistance = type(profile) == "table" and profile.stats and profile.stats.resistance
    if not C.Integer(resistance, -1000, 1000) then return nil, "missing_defense_stat" end
    local shield, base, quality, roll = M.ResolveShield(profile), 1, 0, nil
    if shield then
        roll = C.RollDiceString(shield.dice, 0, rng)
        if not roll then return nil, "invalid_dice" end
        base, quality = roll.total, shield.quality or 0
    end
    return math.max(0, base + resistance + quality),
        {base = base, resistance = resistance, quality = quality, roll = roll, shield = shield ~= nil}
end

-- A tie goes to the defender.
function M.AttackHits(attackTotal, defenseTotal) return attackTotal > defenseTotal end

-- Избегание rolls Уклонение against physical and Сопротивление against magic attacks.
function M.DefenseStatFor(attack)
    return type(attack) == "table" and attack.damageType == "magic" and "resistance" or "evasion"
end

-- Ownership, expiry and exactly-once consumption belong to the runtime queue.
-- This function only resolves the previously validated server attack snapshot.
function M.HandleDefenseReaction(profile, attack, choice, defenseStatKey, useFateDie, rng, fatigueStacks)
    if type(profile) ~= "table" or type(attack) ~= "table" or not C.Integer(attack.attackTotal, -1000, 3000)
        or not C.ParseDice(attack.weaponDice) or (attack.damageType ~= "physical" and attack.damageType ~= "magic") then
        return nil, "invalid_attack"
    end
    if choice ~= "TAKE" and choice ~= "AVOID" and choice ~= "BLOCK" then return nil, "invalid_reaction" end
    if type(useFateDie) ~= "boolean" or (useFateDie and choice ~= "AVOID") then return nil, "invalid_fate_choice" end
    local draft = S.CopyProfile(profile)
    local reaction = {choice = choice}
    local block = 0
    if choice == "AVOID" then
        if defenseStatKey ~= "evasion" and defenseStatKey ~= "resistance" then return nil, "invalid_defense_stat" end
        local err
        draft, reaction.roll = M.ExecuteStatRoll(draft, defenseStatKey, useFateDie, rng, fatigueStacks)
        if not draft then err = reaction.roll; return nil, err end
        if not M.AttackHits(attack.attackTotal, reaction.roll.total) then reaction.avoided = true; return draft, reaction end
    elseif choice == "BLOCK" then
        local err
        draft, err = M.SpendEnergy(draft, C.BLOCK_ENERGY_COST)
        if not draft then return nil, err end
        block, err = M.BlockAbsorb(draft, rng)
        if not block then return nil, err end
        reaction.block = err
    end
    local damageRoll = C.RollDiceString(attack.weaponDice, 0, rng)
    local damaged, result = M.ApplyDamageToUnit(draft, damageRoll.total, attack.damageType, block, rng)
    if not damaged then return nil, result end
    reaction.damage, reaction.damageRoll = result, damageRoll
    return damaged, reaction
end

function M.BuildUnitSyncPayload(unit, canEdit)
    if not unit then return nil end
    local guidStr = tostring(unit:GetGUID())
    local guidLow = C.IdString(unit:GetGUIDLow())
    local isPlayer = unit:ToPlayer() ~= nil
    local tStats = S.ResolveUnitStats(unit)

    if not tStats then
        return {
            guid       = guidStr,
            targetGuid = guidStr,
            guidLow    = guidLow,
            inSystem   = false,
            isPlayer   = isPlayer,
            name       = unit:GetName(),
            canEdit    = canEdit == true,
        }
    end

    local stats = {}
    for k, v in pairs(tStats.stats or {}) do
        if C.StatDefs[k] then stats[k] = v end
    end
    if tStats.isPlayer then
        for _, def in ipairs(C.StatOrder) do
            if (def.category == "combat" or def.category == "mastery") and stats[def.key] == nil then
                stats[def.key] = def.defaultValue
            end
        end
    end

    return {
        guid              = guidStr,
        targetGuid        = guidStr,
        guidLow           = guidLow,
        runtimeGuid       = tStats.runtimeGuid,
        inSystem          = true,
        isPlayer          = tStats.isPlayer,
        name              = tStats.name or unit:GetName(),
        archetype         = tStats.archetype,
        raceId            = tStats.raceId,
        level             = tStats.level or 1,
        roleType          = tStats.roleType,
        isStaticThreshold = tStats.isStaticThreshold,
        curHealth         = tStats.curHealth or 0,
        maxHealth         = math.max(1, tStats.maxHealth or 1),
        curEnergy         = tStats.curEnergy or 0,
        maxEnergy         = math.max(0, tStats.maxEnergy or 0),
        energySpentRound  = tStats.energySpentRound or 0,
        energySpendLimit  = tStats.energySpendLimit or C.MAX_ENERGY_PER_ROUND,
        healDifficulty    = tStats.healDifficulty or C.DEFAULT_HEAL_DIFFICULTY,
        curWounds         = tStats.curWounds or 0,
        maxWounds         = tStats.maxWounds or 3,
        armor             = tStats.armor or 0,
        speed             = tStats.speed or 10,
        weaponDice        = tStats.weaponDice or "1d6",
        blockDice         = tStats.blockDice or "1d4",
        revision          = tStats.revision or 0,
        deathOutcome      = tStats.deathOutcome,
        canEdit           = canEdit == true,
        stats             = stats,
    }
end

-- Group and raid membership is the one read grant that ignores distance, line of sight
-- and the map. Eluna 12.1.5 hands out ObjectGuid as userdata and two handles for one
-- group need not be the same Lua object, so the GUID is compared by its text form.
-- Anything that is not a Player (no GetGroup) and every group-less player is "not group".
function M.SameGroup(playerA, playerB)
    if not playerA or not playerB then return false end
    if type(playerA.GetGroup) ~= "function" or type(playerB.GetGroup) ~= "function" then return false end
    local okA, groupA = pcall(playerA.GetGroup, playerA)
    local okB, groupB = pcall(playerB.GetGroup, playerB)
    if not okA or not okB or groupA == nil or groupB == nil then return false end
    local getGuidA, getGuidB = groupA.GetGUID, groupB.GetGUID
    if type(getGuidA) == "function" and type(getGuidB) == "function" then
        local readA, guidA = pcall(getGuidA, groupA)
        local readB, guidB = pcall(getGuidB, groupB)
        if readA and readB and guidA ~= nil and guidB ~= nil then
            return tostring(guidA) == tostring(guidB)
        end
    end
    -- A stub without GetGUID still identifies one group by its handle.
    return groupA == groupB
end

function M.BroadcastUnitUpdate(unit, aio)
    aio = aio or _G.AIO
    if not unit or not aio or not aio.Handle then return end

    -- In-range players cover local scene turns; group and raid members must receive
    -- ОЗ/ОЭ/stat updates at any distance, behind a wall and across maps, so they are
    -- added explicitly instead of relying on GetPlayersInRange(60) alone.
    local inRange = (unit.GetPlayersInRange and unit:GetPlayersInRange(60))
        or (_G.GetPlayersInWorld and _G.GetPlayersInWorld()) or {}
    local recipients = {}
    for _, plr in ipairs(inRange) do recipients[#recipients + 1] = plr end

    local selfPlayer = unit.ToPlayer and unit:ToPlayer() or nil
    if selfPlayer then
        recipients[#recipients + 1] = selfPlayer
        local group = selfPlayer.GetGroup and selfPlayer:GetGroup()
        if group and type(group.GetMembers) == "function" then
            local okM, members = pcall(group.GetMembers, group)
            if okM and type(members) == "table" then
                for _, member in ipairs(members) do
                    if member then recipients[#recipients + 1] = member end
                end
            end
        end
    end

    local seen = {}
    for _, plr in ipairs(recipients) do
        local low = plr and plr.GetGUIDLow and tostring(plr:GetGUIDLow())
        if low and not seen[low] then
            -- Reading is open to the group at any distance; editing is never widened:
            -- canEdit below still asks the strict RpsTargetContext edit grant.
            if not _G.RpsTargetContext or plr == selfPlayer or M.SameGroup(plr, selfPlayer)
                or _G.RpsTargetContext(plr, unit, false) then
                seen[low] = true
                local canEdit = _G.RpsTargetContext and _G.RpsTargetContext(plr, unit, true) or false
                local payload = M.BuildUnitSyncPayload(unit, canEdit)
                if payload then
                    aio.Handle(plr, C.AIO_PREFIX, "SyncUnit", payload)
                end
            end
        end
    end
end

return M
