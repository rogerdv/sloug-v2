-- Pure combat resolution and NPC combat AI on top of AbilitySystem and CharacterStats.
-- Pure module: no O3DE APIs, no globals, no mutable module-level state, no math.random.
-- All randomness (evasion and misfire rolls) uses state.rng (sim/Rng.lua stream).
--
-- Damage pipeline (per "damage" effect):
--   1. Evasion: if target.derived.evasionChance > 0 and state.rng:Chance(evasionChance) -> "evaded" event
--      and no damage/status from this ability on that target (remaining damage effects of the same cast
--      still roll independently, matching burst's per-bullet structure). Evasion applies ONLY to damage
--      effects; pure status riders apply after damage if the target is still alive.
--   2. Raw damage: unit == "percent" -> (amount / 100) * weapon.damage; unit == "flat" -> amount.
--      Attribute bonus added to raw before multipliers:
--        BasicAttack: melee weapon (damageScope == "bareHand" or minRange <= 1) -> meleeBonus;
--                     magic weapon damageType -> spellBonus; otherwise 0.
--        Abilities (active/sustained): magical damageType -> spellBonus; else meleeBonus when unit == "flat"
--                     or equipped weapon is melee.
--   3. Multipliers: AbilitySystem.GetDamageMultiplier(sheet, scope) where scope = weapon.damageScope for
--      BasicAttack or weapon-typed effects, else "all"; plus (1 + castBonusPercent/100) for non-basic abilities.
--   4. Target resistance: Mental damage uses (1 - derived.mentalResist / 100) so Intelligence resistance and
--      Mental passives (balanced_mind, versatile_blessing) combine once without double counting (iron_skin
--      excludes Mental in data/Abilities.lua). Other types use GetResistanceMultiplier(sheet, damageType).
--   5. Final damage = max(0, floor(rawWithBonus * mult * resMult + 0.5)). Barriers absorb first (sorted by
--      barrier ability id, emitting "barrierAbsorbed" when > 0); the remainder reduces target.hp ("damaged").
--      At hp <= 0 the target dies ("died") and RewardPlayerForKill grants XP once (idempotent via xpGranted).
--
-- Turn status locks (char.turnLock): TurnSimulator snapshots canAct/canMove/canAttack BEFORE statuses tick
-- down at turn start. CanActNow/CanMoveNow/CanAttackNow use that snapshot so "blind for 2 turns" forbids 2 full
-- turns of attacking and "paralize for 3 turns" forbids 3 full turns of acting/moving/attacking.

local Abilities = require("Assets.Scripts.data.Abilities")
local NpcTypes = require("Assets.Scripts.data.NpcTypes")
local AbilitySystem = require("Assets.Scripts.sim.AbilitySystem")
local CharacterStats = require("Assets.Scripts.sim.CharacterStats")
local HexMovement = require("Assets.Scripts.sim.HexMovement")
local Inventory = require("Assets.Scripts.sim.Inventory")
local ItemSystem = require("Assets.Scripts.sim.ItemSystem")
local GridCoordinates = require("Assets.Scripts.Utils.GridCoordinates")
local RectMapGenerator = require("Assets.Scripts.sim.RectMapGenerator")

local CombatSystem = {}

--- Returns whether a damage type is magical (receives the Intelligence spellBonus on abilities).
-- @param damageType string: resolved DamageTypes id
-- @return boolean: true for Fire, Ice, Lightning, Magic, Divine, Nil or Mental
local function isMagicDamageType(damageType)
    return damageType == "Fire" or damageType == "Ice" or damageType == "Lightning"
        or damageType == "Magic" or damageType == "Divine" or damageType == "Nil"
        or damageType == "Mental"
end

--- Returns whether an ability definition has at least one damage effect.
-- @param def table: ability definition from data/Abilities.lua
-- @return boolean: true when def.effects contains a "damage" effect
local function abilityHasDamage(def)
    for _, effect in ipairs(def.effects or {}) do
        if effect.type == "damage" then
            return true
        end
    end
    return false
end

--- Returns whether an ability definition has at least one damage or status effect (usable offensively by AI).
-- @param def table: ability definition
-- @return boolean: true when it deals damage or applies a status
local function abilityHasOffensiveEffect(def)
    for _, effect in ipairs(def.effects or {}) do
        if effect.type == "damage" or effect.type == "status" then
            return true
        end
    end
    return false
end

--- Returns whether an ability at a given level consists purely of status effects (no damage).
-- @param abilityId string: ability id
-- @param level number: ability level (>= 1)
-- @return boolean: true when all effects are statuses and at least one status exists
local function isPureStatusAbility(abilityId, level)
    local effects = AbilitySystem.GetEffects(abilityId, level)
    local hasStatus = false
    for _, effect in ipairs(effects) do
        if effect.type == "status" then
            hasStatus = true
        elseif effect.type == "damage" then
            return false
        end
    end
    return hasStatus
end

--- Returns the first living character standing on (col, row), iterating state.actorOrder deterministically.
-- @param state table: simulation state (actors map and actorOrder array)
-- @param col number: target column
-- @param row number: target row
-- @return table or nil: living character table, or nil if the cell has no living occupant
function CombatSystem.GetLivingActorAt(state, col, row)
    for _, id in ipairs(state.actorOrder or {}) do
        local char = state.actors[id]
        if char and char.alive and char.col == col and char.row == row then
            return char
        end
    end
    return nil
end

--- Whether a character can perform any action right now (respecting the turn-start turnLock snapshot).
-- @param char table: character table
-- @return boolean: true when alive and allowed to act
function CombatSystem.CanActNow(char)
    if not char or not char.alive then
        return false
    end
    if char.turnLock ~= nil then
        return char.turnLock.canAct == true
    end
    return AbilitySystem.CanAct(char.statuses)
end

--- Whether a character can move right now (respecting turnLock snapshot).
-- @param char table: character table
-- @return boolean: true when alive and allowed to move
function CombatSystem.CanMoveNow(char)
    if not char or not char.alive then
        return false
    end
    if char.turnLock ~= nil then
        return char.turnLock.canMove == true
    end
    return AbilitySystem.CanMove(char.statuses)
end

--- Whether a character can attack right now (blind or paralyzed forbids attacks, respecting turnLock).
-- @param char table: character table
-- @return boolean: true when alive and allowed to attack
function CombatSystem.CanAttackNow(char)
    if not char or not char.alive then
        return false
    end
    if char.turnLock ~= nil then
        return char.turnLock.canAttack == true
    end
    return AbilitySystem.CanAttack(char.statuses)
end

--- Grants kill experience to the player once per victim (idempotent through victim.xpGranted).
-- Credit rule (Player and NPCs.txt: killing monsters gives experience): the player earns victim.xpReward if
-- the victim belongs to a different faction from the player AND either the player landed the killing blow
-- (killerId == player.id) or the player engaged the victim earlier (victim.engagedByPlayer: dealt damage or
-- applied a status, e.g. bleeding ticking after the player's turn or a damage-over-time tick killing it).
-- Safe to call on any "died" event from any cause; never grants XP twice for the same victim.
-- @param state table: simulation state (actors, playerId)
-- @param victim table: character that died
-- @param killerId number or nil: actor id of whoever caused the death (may be nil)
-- @param events table: event array to append xpGained / levelUp events into
-- @return number: XP amount granted (0 when no XP was awarded)
function CombatSystem.RewardPlayerForKill(state, victim, killerId, events)
    if not state or not victim or victim.isPlayer or victim.xpGranted then
        return 0
    end
    victim.xpGranted = true

    local player = state.actors[state.playerId]
    if not player or not player.alive then
        return 0
    end
    if victim.faction == player.faction then
        return 0
    end

    local credited = (killerId ~= nil and killerId == player.id) or victim.engagedByPlayer == true
    local amount = victim.xpReward or 0
    if not credited or amount <= 0 then
        return 0
    end

    local levelsGained = CharacterStats.GrantExperience(player, amount)
    events[#events + 1] = {
        type = "xpGained",
        actorId = player.id,
        victimId = victim.id,
        amount = amount,
        xp = player.xp,
        level = player.sheet.level,
    }

    if levelsGained > 0 then
        events[#events + 1] = {
            type = "levelUp",
            actorId = player.id,
            levelsGained = levelsGained,
            level = player.sheet.level,
            attributePoints = player.sheet.attributePoints,
            abilityPoints = player.sheet.abilityPoints,
        }
    end

    return amount
end

--- Internal helper: marks death bookkeeping on a character and emits the died event + kill XP.
-- @param state table: simulation state
-- @param victim table: character whose hp reached <= 0 (only acts when victim.alive is still true)
-- @param killerId number or nil: killing blow actor id
-- @param events table: event array to append to
local function handleDeath(state, victim, killerId, events)
    if not victim.alive then
        return
    end
    victim.hp = 0
    victim.alive = false
    victim.sustained = {}
    victim.barriers = {}
    victim.statuses = {}
    victim.statusSources = {}

    events[#events + 1] = {
        type = "died",
        actorId = victim.id,
        killerId = killerId,
    }
    CombatSystem.RewardPlayerForKill(state, victim, killerId, events)
end

--- Internal helper: applies one already-rolled "damage" effect from attacker to target.
-- Handles evasion, attribute bonus, multipliers, resistance, barriers, HP loss, death and events.
-- @param state table: simulation state (uses state.rng for evasion)
-- @param attacker table: attacking character
-- @param target table: target character
-- @param effect table: evaluated "damage" effect (damageType, unit, amount, failChance)
-- @param abilityId string: ability id for event labels ("BasicAttack" for basic attacks)
-- @param isBasicAttack boolean: true for basic weapon attacks (weapon range/damageScope, no Dex cast bonus)
-- @param events table: event array to append to
-- @return boolean, boolean: target alive and hit connected
local function applyDamageEffect(state, attacker, target, effect, abilityId, isBasicAttack, events)
    if not target.alive then
        return false
    end

    local evasion = target.derived.evasionChance or 0
    if not effect.secondary and evasion > 0 and state.rng:Chance(evasion) then
        events[#events + 1] = {
            type = "evaded",
            actorId = target.id,
            sourceId = attacker.id,
            abilityId = abilityId,
        }
        return target.alive, false
    end

    local weapon = attacker.weapon or {}
    local weaponMinRange = weapon.minRange or 1
    local dmgType = effect.componentType or effect.damageType
    if dmgType == "weapon" or dmgType == nil then
        dmgType = weapon.damageType or "Physical"
    end

    local raw = 0.0
    if effect.unit == "percent" then
        raw = (effect.amount / 100.0) * (effect.componentDamage or weapon.damage or 0)
    else
        raw = effect.amount or 0
    end

    -- Attribute bonus on the raw base before multipliers.
    local attrBonus = 0
    local scope = "all"
    if isBasicAttack then
        scope = weapon.damageScope or "all"
        if weapon.damageScope == "bareHand" or weaponMinRange <= 1 then
            attrBonus = attacker.derived.meleeBonus or 0
        elseif isMagicDamageType(weapon.damageType) then
            attrBonus = attacker.derived.spellBonus or 0
        end
    else
        if effect.damageType == "weapon" then
            scope = weapon.damageScope or "all"
        end
        if isMagicDamageType(dmgType) then
            attrBonus = attacker.derived.spellBonus or 0
        elseif effect.unit == "flat" or weaponMinRange <= 1 then
            attrBonus = attacker.derived.meleeBonus or 0
        end
    end

    local mult = AbilitySystem.GetDamageMultiplier(ItemSystem.GetEffectiveSheet(attacker), scope)
    mult = mult * ItemSystem.GetEquipmentDamageMultiplier(attacker, scope)
    if not isBasicAttack then
        -- Dexterity improves casted abilities (active/sustained), never basic attacks.
        mult = mult * (1.0 + (attacker.derived.castBonusPercent or 0) / 100.0)
    end

    local resMult = 1.0
    if dmgType == "Mental" then
        -- derived.mentalResist includes Intelligence, passives and item resistances.
        resMult = math.max(0.0, 1.0 - (target.derived.mentalResist or 0) / 100.0)
    else
        -- Combine passive resistances with item protection/resistance percentages (capped at 100%).
        local passiveResist = (1.0 - AbilitySystem.GetResistanceMultiplier(ItemSystem.GetEffectiveSheet(target), dmgType)) * 100.0
        local totalResist = math.max(0.0, math.min(100.0,
            passiveResist + ItemSystem.GetItemResistancePercent(target, dmgType)))
        resMult = 1.0 - totalResist / 100.0
    end

    if effect.secondary then
        attrBonus = 0
    end
    local dmg = math.max(0, math.floor((raw + attrBonus) * mult * resMult + 0.5))
    local remainingDmg = dmg
    local absorbedTotal = 0

    -- Barriers absorb before HP, iterated in sorted ability-id order; exhausted barriers are removed.
    if target.barriers and #target.barriers > 0 and remainingDmg > 0 then
        table.sort(target.barriers, function(a, b)
            return a.id < b.id
        end)
        local kept = {}
        for _, barrier in ipairs(target.barriers) do
            if remainingDmg > 0 and barrier.amount > 0 then
                local absorbed = math.min(barrier.amount, remainingDmg)
                barrier.amount = barrier.amount - absorbed
                remainingDmg = remainingDmg - absorbed
                absorbedTotal = absorbedTotal + absorbed
            end
            if barrier.amount > 0 then
                kept[#kept + 1] = barrier
            end
        end
        target.barriers = kept
    end

    if absorbedTotal > 0 then
        events[#events + 1] = {
            type = "barrierAbsorbed",
            actorId = target.id,
            sourceId = attacker.id,
            abilityId = abilityId,
            amount = absorbedTotal,
            hpLeft = math.max(0, target.hp),
        }
    end

    local hpLoss = math.max(0, math.min(target.hp, remainingDmg))
    target.hp = math.max(0, target.hp - remainingDmg)

    -- A connecting (non-evaded) damage effect marks engagement and last damager for XP attribution.
    target.lastDamagedBy = attacker.id
    if attacker.isPlayer then
        target.engagedByPlayer = true
    end

    events[#events + 1] = {
        type = "damaged",
        actorId = target.id,
        sourceId = attacker.id,
        abilityId = abilityId,
        amount = hpLoss,
        absorbed = absorbedTotal,
        hpLeft = math.max(0, target.hp),
        damageType = dmgType,
        source = isBasicAttack and "basicAttack" or "ability",
    }

    if target.hp <= 0 then
        handleDeath(state, target, attacker.id, events)
    end
    return target.alive, true
end

--- Internal helper: applies all rolled "status" effects to a living target in effect definition order.
-- @param state table: simulation state (unused beyond interface consistency)
-- @param source table: character applying the statuses
-- @param target table: receiving character (only receives statuses while alive)
-- @param triggered table: array of evaluated effects (non-status entries are ignored)
-- @param events table: event array to append statusApplied events into
local function applyStatusEffectsToTarget(state, source, target, triggered, events)
    if not target.alive then
        return
    end

    for _, effect in ipairs(triggered) do
        if effect.type == "status" and target.alive then
            AbilitySystem.ApplyStatus(target.statuses, effect)
            target.statusSources[effect.status] = source.id
            if source.isPlayer then
                target.engagedByPlayer = true
            end
            if (effect.damagePerTurn or 0) > 0 then
                target.lastDamagedBy = source.id
            end

            local turnsLeft = effect.duration
            for _, active in ipairs(target.statuses) do
                if active.status == effect.status then
                    turnsLeft = active.turnsLeft
                    break
                end
            end

            events[#events + 1] = {
                type = "statusApplied",
                actorId = target.id,
                sourceId = source.id,
                status = effect.status,
                duration = effect.duration,
                turnsLeft = turnsLeft,
                damagePerTurn = effect.damagePerTurn,
            }
        end
    end
end

--- Collect the damage components of a weapon and the actual round fired.
-- @param weapon table: effective weapon profile
-- @param ammo table or nil: consumed round
-- @return table: ordered damage components
local function shotComponents(weapon, ammo)
    local components = {}
    for _, component in ipairs(weapon.damageTypes or {}) do
        components[#components + 1] = component
    end
    if #components == 0 then
        components[1] = { damageType = weapon.damageType or "Physical", amount = weapon.damage or 1 }
    end
    for _, damageType in ipairs(ammo and ammo.extraDamageTypes or {}) do
        components[#components + 1] = { damageType = damageType,
            amount = math.max(1, math.floor((weapon.damage or 1) * 0.25 + 0.5)) }
    end
    for _, bonus in ipairs(ammo and ammo.bonuses or {}) do
        if bonus.kind == "extraDamageType" then
            components[#components + 1] = bonus
        end
    end
    return components
end

--- Performs a basic weapon attack using one matching round when required.
-- Range is the weapon's [minRange, maxRange] (soldier rifle 4-5 cannot hit adjacent; monk/bayonet melee is 1).
-- Consumes the attacker's turn when TurnSimulator executes it for the player (returns ok, reason, events).
-- @param state table: simulation state
-- @param attacker table: attacking character
-- @param target table: target character (must be a living hostile)
-- @return boolean, string or nil, table: success, rejection reason (on failure) and ordered events
function CombatSystem.BasicAttack(state, attacker, target)
    local events = {}
    if not attacker or not attacker.alive then
        return false, "Attacker is dead", events
    end
    if not target or not target.alive then
        return false, "Target is dead or invalid", events
    end
    if attacker.id == target.id then
        return false, "Cannot attack yourself", events
    end
    if attacker.faction == target.faction then
        return false, "Cannot attack an ally", events
    end
    if not CombatSystem.CanAttackNow(attacker) then
        return false, "Cannot attack (blind or paralyzed)", events
    end

    local weapon = attacker.weapon or {}
    local minRange = weapon.minRange or 1
    local maxRange = weapon.maxRange or minRange
    local distance = GridCoordinates.Distance(attacker.col, attacker.row, target.col, target.row)
    if distance < minRange or distance > maxRange then
        return false, "Target is out of weapon range (" .. minRange .. "-" .. maxRange .. " tiles)", events
    end

    -- Ammo-requiring weapons consume one matching round per shot (Docs/Item system.txt).
    local ammoOk, ammoErr, consumedAmmo = ItemSystem.ConsumeAmmoForShot(attacker, weapon)
    if not ammoOk then
        return false, ammoErr or "Not enough ammo", events
    end

    -- Basic attacks cost 0 energy; ammo is handled above.
    events[#events + 1] = {
        type = "basicAttack",
        actorId = attacker.id,
        targetId = target.id,
        weaponFamily = weapon.family,
        ammoId = consumedAmmo and consumedAmmo.definitionId or nil,
    }

    for index, component in ipairs(shotComponents(weapon, consumedAmmo)) do
        if not target.alive then
            break
        end
        local effect = {
            type = "damage",
            damageType = component.damageType,
            unit = "flat",
            amount = component.amount,
            secondary = index > 1,
            failChance = 0,
        }
        local _, connected = applyDamageEffect(state, attacker, target, effect, "BasicAttack", true, events)
        if not connected then
            return true, nil, events
        end
    end

    -- Item on-hit status bonuses apply once per connecting basic attack while the target lives.
    if target.alive then
        for _, bonus in ipairs(ItemSystem.GetOnHitStatuses(attacker)) do
            local statusEffect = {
                status = bonus.status,
                duration = bonus.turns or 1,
                damagePerTurn = bonus.damagePerTurn or 0,
            }
            AbilitySystem.ApplyStatus(target.statuses, statusEffect)
            if target.statusSources ~= nil then
                target.statusSources[statusEffect.status] = attacker.id
            end
            if attacker.isPlayer then
                target.engagedByPlayer = true
            end
            if (statusEffect.damagePerTurn or 0) > 0 then
                target.lastDamagedBy = attacker.id
            end
            events[#events + 1] = {
                type = "statusApplied",
                actorId = target.id,
                sourceId = attacker.id,
                status = statusEffect.status,
                duration = statusEffect.duration,
                turnsLeft = statusEffect.duration,
                damagePerTurn = statusEffect.damagePerTurn,
            }
        end
    end

    return true, nil, events
end

--- Resolves the target list for a non-toggle active ability after target legality was checked.
-- Radius > 0: all living enemies of caster (faction ~= actor.faction) within radius of (centerCol, centerRow),
-- in state.actorOrder order (never hits the caster or allies). Radius == 0: self for targetType "self",
-- targetActor for "target", living enemies standing on (centerCol, centerRow) for "location".
-- @param state table: simulation state
-- @param actor table: casting character
-- @param def table: ability definition
-- @param level number: ability level
-- @param targetActor table or nil: primary target actor (for targetType == "target")
-- @param centerCol number: target center column
-- @param centerRow number: target center row
-- @return table: array of target character tables
local function resolveActiveTargets(state, actor, def, level, targetActor, centerCol, centerRow)
    local targets = {}
    local radius = AbilitySystem.GetRadius(def.id, level)

    if radius > 0 then
        for _, id in ipairs(state.actorOrder or {}) do
            local candidate = state.actors[id]
            if candidate and candidate.alive and candidate.faction ~= actor.faction
                and GridCoordinates.Distance(centerCol, centerRow, candidate.col, candidate.row) <= radius then
                targets[#targets + 1] = candidate
            end
        end
        return targets
    end

    if def.targetType == "self" then
        targets[#targets + 1] = actor
    elseif def.targetType == "target" and targetActor then
        targets[#targets + 1] = targetActor
    else
        -- location with radius 0: any hostile living actors standing on the target cell
        for _, id in ipairs(state.actorOrder or {}) do
            local candidate = state.actors[id]
            if candidate and candidate.alive and candidate.faction ~= actor.faction
                and candidate.col == centerCol and candidate.row == centerRow then
                targets[#targets + 1] = candidate
            end
        end
    end
    return targets
end

--- Uses (or toggles) an active or sustained ability from actor.
-- targetInfo: optional table { targetId = number|nil, col = number|nil, row = number|nil }.
-- Rules:
--   * Passive abilities cannot be activated. Actor must be alive and CanActNow.
--   * targetType "self" always centers on and targets the caster (ignores targetInfo).
--   * targetType "target" requires a living targetActor whose faction differs from actor.faction.
--   * targetType "location" requires targetInfo.col/row to be a cell inside state.map.
--   * Active abilities with damage also require CanAttackNow (so blind blocks them); active abilities with
--     only status effects (paralize, color_explosion) only require CanActNow. Sustains require CanActNow.
--   * Toggling OFF an active sustain costs nothing, consumes no turn and emits sustainToggled(active=false).
--   * Toggling ON a sustain pays energyCost/ammoCost, activates it, creates barriers and applies self
--     statuses, and does NOT deal immediate aura damage (aura damage pulses on actor turn start).
-- @param state table: simulation state (mutated in place: actors' hp/energy/statuses/barriers, state.rng)
-- @param actor table: casting character
-- @param abilityId string: ability id from data/Abilities.lua
-- @param targetInfo table or nil: { targetId = ..., col = ..., row = ... }
-- @return boolean, string or nil, table, boolean: ok, rejection reason, ordered events, consumedTurn
function CombatSystem.UseAbility(state, actor, abilityId, targetInfo)
    local events = {}
    local def = Abilities[abilityId]
    if not def then
        return false, "Unknown ability: " .. tostring(abilityId), events, false
    end
    if not actor or not actor.alive then
        return false, "Actor is dead", events, false
    end
    if def.kind == "passive" then
        return false, "Passive abilities cannot be activated", events, false
    end
    if not CombatSystem.CanActNow(actor) then
        return false, "Actor cannot act (paralyzed)", events, false
    end

    local info = targetInfo or {}
    local targetActor = info.targetId and state.actors[info.targetId] or nil
    local centerCol, centerRow = actor.col, actor.row
    local targetDistance = 0

    if def.targetType == "self" then
        targetActor = actor
    elseif def.targetType == "target" then
        if not targetActor or not targetActor.alive then
            return false, "Target actor is invalid or dead", events, false
        end
        if targetActor.faction == actor.faction then
            return false, "Target is not an enemy of the caster", events, false
        end
        centerCol, centerRow = targetActor.col, targetActor.row
        targetDistance = GridCoordinates.Distance(actor.col, actor.row, centerCol, centerRow)
    else -- location
        local col, row = info.col, info.row
        if type(col) ~= "number" or type(row) ~= "number" then
            return false, "Target location coordinates are required", events, false
        end
        local cell = RectMapGenerator.GetCell(state.map, col, row)
        if not cell then
            return false, "Target cell is outside the map", events, false
        end
        centerCol, centerRow = col, row
        targetDistance = GridCoordinates.Distance(actor.col, actor.row, centerCol, centerRow)
    end

    if def.kind == "active" and abilityHasDamage(def) and not CombatSystem.CanAttackNow(actor) then
        return false, "Cannot attack (blind or paralyzed)", events, false
    end

    -- Sustained toggle OFF: free, no turn consumed.
    if def.kind == "sustained" and CharacterStats.IsSustainedActive(actor, abilityId) then
        CharacterStats.StopSustained(actor, abilityId)
        events[#events + 1] = {
            type = "sustainToggled",
            actorId = actor.id,
            abilityId = abilityId,
            active = false,
            reason = "manual",
        }
        return true, nil, events, false
    end

    local sheet = ItemSystem.GetEffectiveSheet(actor)
    local level = AbilitySystem.GetAbilityLevel(sheet, abilityId)
    local weapon = actor.weapon or {}
    local rounds = def.ammoCost or 0
    if rounds > 0 and not weapon.requiresAmmo then
        return false, "This ability requires a ranged ammunition weapon", events, false
    end
    local context = {
        energy = actor.energy,
        ammo = ItemSystem.CountAvailableAmmo(actor, weapon),
        weaponMinRange = weapon.minRange,
        weaponMaxRange = weapon.maxRange,
        targetDistance = targetDistance,
        isSustainedActive = false,
    }
    local canUse, reason = AbilitySystem.CanUseAbility(sheet, abilityId, context)
    if not canUse then
        return false, reason, events, false
    end

    -- Roll effects before paying costs so an invalid roll (e.g. missing rng) never drains resources.
    local triggered, failedOrReason = AbilitySystem.RollEffects(abilityId, level, state.rng)
    if not triggered then
        return false, tostring(failedOrReason), events, false
    end
    local failedCount = failedOrReason or 0

    actor.energy = actor.energy - (def.energyCost or 0)
    -- CanUseAbility verified the complete cost before any resources were spent.
    local fired = {}
    for index = 1, rounds do
        local _, _, ammo = ItemSystem.ConsumeAmmoForShot(actor, weapon)
        fired[index] = ammo
    end
    local consumedTurn = def.consumesTurn == true

    events[#events + 1] = {
        type = "abilityUsed",
        actorId = actor.id,
        abilityId = abilityId,
        level = level,
        targetId = targetActor and targetActor.id or nil,
        targetCol = centerCol,
        targetRow = centerRow,
        consumesTurn = consumedTurn,
    }

    if failedCount > 0 then
        events[#events + 1] = {
            type = "misfire",
            actorId = actor.id,
            abilityId = abilityId,
            failedCount = failedCount,
        }
    end

    if def.kind == "sustained" then
        actor.sustained[abilityId] = true
        for _, effect in ipairs(triggered) do
            if effect.type == "barrier" then
                actor.barriers[#actor.barriers + 1] = {
                    id = abilityId,
                    amount = math.max(0, math.floor(effect.amount + 0.5)),
                }
            end
        end
        applyStatusEffectsToTarget(state, actor, actor, triggered, events)
        events[#events + 1] = {
            type = "sustainToggled",
            actorId = actor.id,
            abilityId = abilityId,
            active = true,
            level = level,
        }
        return true, nil, events, consumedTurn
    end

    local targets = resolveActiveTargets(state, actor, def, level, targetActor, centerCol, centerRow)
    for _, target in ipairs(targets) do
        if target.alive then
            -- Apply damage effects in definition order, stopping on a dead target...
            for _, effect in ipairs(triggered) do
                if target.alive and effect.type == "damage" then
                    if effect.damageType == "weapon" and effect.unit == "percent" then
                        for i, part in ipairs(shotComponents(weapon, fired[effect.effectIndex])) do
                            local hit = { damageType = "weapon", unit = "percent", amount = effect.amount,
                                componentType = part.damageType, componentDamage = part.amount, secondary = i > 1 }
                            local alive, connected = applyDamageEffect(state, actor, target, hit, abilityId, false, events)
                            if not alive or not connected then break end
                        end
                    else
                        applyDamageEffect(state, actor, target, effect, abilityId, false, events)
                    end
                end
            end
            -- ...and only apply statuses if the target survived the damage.
            if target.alive then
                applyStatusEffectsToTarget(state, actor, target, triggered, events)
            end
        end
    end

    return true, nil, events, consumedTurn
end

--- Pulses all active sustained damage auras owned by actor on its turn start.
-- Iterates active sustained ability ids sorted alphabetically. Only abilities with level > 0 and at least
-- one "damage" effect pulse. Radius comes from AbilitySystem.GetRadius (energetic_aura: 1 + floor(level/5),
-- so level 5 reaches radius 2). Damages living enemies inside radius in state.actorOrder order; never hurts
-- the aura owner or allies. Emits "auraPulsed" before the pulse's damage events for each aura.
-- @param state table: simulation state (mutated in place)
-- @param actor table: character whose turn is starting (aura owner)
-- @return table: ordered array of auraPulsed / barrierAbsorbed / damaged / died / xpGained / levelUp events
function CombatSystem.PulseSustainedAuras(state, actor)
    local events = {}
    if not actor or not actor.alive then
        return events
    end

    local activeIds = {}
    for abilityId, isActive in pairs(actor.sustained or {}) do
        if isActive == true then
            activeIds[#activeIds + 1] = abilityId
        end
    end
    table.sort(activeIds)

    for _, abilityId in ipairs(activeIds) do
        local level = math.max(AbilitySystem.GetAbilityLevel(actor.sheet, abilityId),
            ItemSystem.GetEffectiveAbilityLevel(actor, abilityId))
        if level > 0 then
            local damageEffects = {}
            for _, effect in ipairs(AbilitySystem.GetEffects(abilityId, level)) do
                if effect.type == "damage" then
                    damageEffects[#damageEffects + 1] = effect
                end
            end

            if #damageEffects > 0 then
                local radius = AbilitySystem.GetRadius(abilityId, level)
                events[#events + 1] = {
                    type = "auraPulsed",
                    actorId = actor.id,
                    abilityId = abilityId,
                    radius = radius,
                    level = level,
                }

                local targets = {}
                for _, id in ipairs(state.actorOrder or {}) do
                    local candidate = state.actors[id]
                    if candidate and candidate.alive and candidate.faction ~= actor.faction
                        and GridCoordinates.Distance(actor.col, actor.row, candidate.col, candidate.row) <= radius then
                        targets[#targets + 1] = candidate
                    end
                end

                for _, target in ipairs(targets) do
                    for _, effect in ipairs(damageEffects) do
                        if target.alive then
                            applyDamageEffect(state, actor, target, effect, abilityId, false, events)
                        end
                    end
                end
            end
        end
    end

    return events
end

--- Uses a consumable item from the actor's inventory (self potions/scrolls or thrown flasks).
-- Self effects (heal, energy, cure) delegate to ItemSystem.UseItem. Thrown damage items require
-- targetInfo.col/row within the effect range and hit living enemies of the actor inside the radius
-- (or on the target cell when radius == 0) in state.actorOrder order.
-- @param state table: simulation state (mutated in place; uses state.rng for evasion rolls)
-- @param actor table: character using the item
-- @param itemOrIndex table or number: item instance or inventory array index
-- @param targetInfo table or nil: { col = number, row = number } for thrown items
-- @return boolean, string or nil, table, boolean: ok, rejection reason, ordered events, consumedTurn
function CombatSystem.UseItem(state, actor, itemOrIndex, targetInfo)
    local events = {}
    if not actor or not actor.alive then
        return false, "Actor is dead", events, false
    end
    if not CombatSystem.CanActNow(actor) then
        return false, "Actor cannot act (paralyzed)", events, false
    end
    if type(actor.inventory) ~= "table" then
        return false, "Actor has no inventory", events, false
    end
    local item = Inventory.ResolveItem(actor.inventory, itemOrIndex)
    if item == nil then
        return false, "Item is not in the character inventory", events, false
    end
    local itemId = item.definitionId or item.id or "unknown"
    local effect = item.effect
    if type(effect) ~= "table" then
        return false, "Item has no use effect", events, false
    end
    local consumesTurn = ItemSystem.ConsumesTurn(item)

    if effect.type == "heal" or effect.type == "energy" or effect.type == "cure" then
        if targetInfo then
            return false, "This item must be used on yourself", {}, false
        end
        local ok, err, usedEvents = ItemSystem.UseItem(actor, item)
        if not ok then
            return false, err, {}, false
        end
        for _, ev in ipairs(usedEvents) do
            events[#events + 1] = ev
        end
        return true, nil, events, consumesTurn
    end

    if effect.type ~= "damage" or effect.thrown ~= true then
        return false, "Item effect requires a target", {}, false
    end

    local info = targetInfo or {}
    local col, row = info.col, info.row
    if type(col) ~= "number" or type(row) ~= "number" then
        return false, "Target location coordinates are required", {}, false
    end
    if RectMapGenerator.GetCell(state.map, col, row) == nil then
        return false, "Target cell is outside the map", {}, false
    end
    local minRange = effect.minRange or 1
    local maxRange = effect.maxRange or minRange
    local distance = GridCoordinates.Distance(actor.col, actor.row, col, row)
    if distance < minRange or distance > maxRange then
        return false, "Target is out of item range (" .. minRange .. "-" .. maxRange .. " tiles)", {}, false
    end

    Inventory.RemoveItem(actor.inventory, item, 1)
    events[#events + 1] = {
        type = "itemUsed",
        actorId = actor.id,
        itemId = itemId,
        effect = "damage",
        damageType = effect.damageType,
        targetCol = col,
        targetRow = row,
        consumesTurn = consumesTurn,
    }

    local radius = effect.radius or 0
    local targets = {}
    if radius > 0 then
        for _, id in ipairs(state.actorOrder or {}) do
            local candidate = state.actors[id]
            if candidate and candidate.alive and candidate.faction ~= actor.faction
                and GridCoordinates.Distance(col, row, candidate.col, candidate.row) <= radius then
                targets[#targets + 1] = candidate
            end
        end
    else
        local candidate = CombatSystem.GetLivingActorAt(state, col, row)
        if candidate and candidate.faction ~= actor.faction then
            targets[1] = candidate
        end
    end

    local damageEffect = {
        type = "damage",
        damageType = effect.damageType or "Physical",
        unit = "flat",
        amount = effect.amount or 0,
        failChance = 0,
    }
    for _, target in ipairs(targets) do
        if target.alive then
            local alive, connected = applyDamageEffect(state, actor, target, damageEffect, itemId, false, events)
            if alive and connected then
                for _, bonus in ipairs(item.bonuses or {}) do
                    if bonus.kind == "extraDamageType" then
                        local extra = { damageType = bonus.damageType, amount = bonus.amount,
                            unit = "flat", secondary = true }
                        applyDamageEffect(state, actor, target, extra, itemId, false, events)
                    end
                end
            end
        end
    end

    return true, nil, events, consumesTurn
end

--- Computes a lexicographic ranking tuple for an NPC candidate position (lower is better).
-- Priority: (1) inside desired weapon band [wMin, wMax] -> tier 0, else tier 1; (2) smaller |d - preferredRange|;
-- (3) smaller distance d to the player. Ties are broken by fixed direction iteration order.
-- @param col number: candidate column
-- @param row number: candidate row
-- @param player table: target player character
-- @param wMin number: weapon minimum range
-- @param wMax number: weapon maximum range
-- @param preferredRange number: preferred distance to the player
-- @return number, number, number: tier (0 best), abs(d - preferredRange), distance d
local function scoreNpcPosition(col, row, player, wMin, wMax, preferredRange)
    local d = GridCoordinates.Distance(col, row, player.col, player.row)
    local tier = (d >= wMin and d <= wMax) and 0 or 1
    return tier, math.abs(d - preferredRange), d
end

--- Returns true when position A ranks strictly better than position B (lexicographic tuple comparison).
-- @param a1 number, a2 number, a3 number: tuple A (tier, prefDiff, distance)
-- @param b1 number, b2 number, b3 number: tuple B
-- @return boolean: true when A is strictly better than B
local function isStrictlyBetterScore(a1, a2, a3, b1, b2, b3)
    if a1 ~= b1 then
        return a1 < b1
    end
    if a2 ~= b2 then
        return a2 < b2
    end
    return a3 < b3
end

--- Executes one NPC's turn action (at most ONE action per NPC per round: ability, basic attack, or move).
-- Target is the player. Order of consideration:
--   1. Learned active abilities (level > 0) sorted alphabetically by id that deal damage or apply status,
--      with targetType == "target", within aggroRange and passing CanUseAbility. Pure-status abilities are
--      skipped when the player already has all statuses they apply. First usable ability runs via UseAbility
--      and ends the NPC's action (even if an offensive damage roll misses, the turn is spent).
--   2. Basic attack when CanAttackNow(npc) and player distance is inside weapon [minRange, maxRange].
--   3. One-tile step (when CanMoveNow(npc)): stays put when already inside [weaponMinRange, preferredRange];
--      otherwise evaluates the 6 hex directions in fixed order {"North","NEast","SEast","South","SWest","NWest"}
--      using HexMovement.ValidateStep and rejecting cells occupied by a living actor, moving only to a cell
--      that strictly improves scoreNpcPosition (tie-broken by fixed direction order). Emits "moved".
-- A paralyzed NPC (not CanActNow) does nothing and returns an empty event array (loses its action).
-- @param state table: simulation state
-- @param npc table: NPC character table
-- @return table: ordered array of events produced by this NPC's action
function CombatSystem.RunNpcTurn(state, npc)
    local events = {}
    if not npc or not npc.alive or not CombatSystem.CanActNow(npc) then
        return events
    end

    local player = state.actors[state.playerId]
    if not player or not player.alive then
        return events
    end

    local typeDef = (npc.npcType and NpcTypes[npc.npcType]) or nil
    local aggroRange = (typeDef and typeDef.aggroRange) or 8
    local preferredRange = (typeDef and typeDef.preferredRange) or 1
    local weapon = npc.weapon or {}
    local wMin = weapon.minRange or 1
    local wMax = weapon.maxRange or wMin
    local distance = GridCoordinates.Distance(npc.col, npc.row, player.col, player.row)

    -- 1. Active abilities in alphabetical priority order.
    local candidateIds = {}
    for abilityId, level in pairs(npc.sheet.levels or {}) do
        local def = Abilities[abilityId]
        if level > 0 and def and def.kind == "active" and abilityHasOffensiveEffect(def) then
            candidateIds[#candidateIds + 1] = abilityId
        end
    end
    table.sort(candidateIds)

    for _, abilityId in ipairs(candidateIds) do
        local def = Abilities[abilityId]
        if def.targetType == "target" and distance <= aggroRange then
            local level = npc.sheet.levels[abilityId]
            local context = {
                energy = npc.energy,
                ammo = npc.ammo,
                weaponMinRange = wMin,
                weaponMaxRange = wMax,
                targetDistance = distance,
                isSustainedActive = false,
            }
            local skip = false
            if isPureStatusAbility(abilityId, level) then
                -- Do not waste the NPC's action re-applying a status that is already active on the player.
                skip = true
                for _, effect in ipairs(AbilitySystem.GetEffects(abilityId, level)) do
                    if effect.type == "status" and not AbilitySystem.HasStatus(player.statuses, effect.status) then
                        skip = false
                    end
                end
            end

            if not skip then
                local canUse = AbilitySystem.CanUseAbility(npc.sheet, abilityId, context)
                if canUse then
                    local ok, _, abilityEvents = CombatSystem.UseAbility(state, npc, abilityId, { targetId = player.id })
                    if ok then
                        for _, ev in ipairs(abilityEvents) do
                            events[#events + 1] = ev
                        end
                        return events
                    end
                end
            end
        end
    end

    -- 2. Basic weapon attack when in weapon range and able to attack.
    if CombatSystem.CanAttackNow(npc) and distance >= wMin and distance <= wMax then
        local ok, _, attackEvents = CombatSystem.BasicAttack(state, npc, player)
        if ok then
            for _, ev in ipairs(attackEvents) do
                events[#events + 1] = ev
            end
            return events
        end
    end

    -- 3. Movement of 1 hex toward a better tactical position.
    if CombatSystem.CanMoveNow(npc) then
        local standMax = math.max(wMin, preferredRange)
        local alreadyStationary = (distance >= wMin and distance <= standMax)

        if not alreadyStationary then
            local directions = { "North", "NEast", "SEast", "South", "SWest", "NWest" } -- Fixed priority, local table
            local bestCell = nil
            local bestDir = nil
            local bestT1, bestT2, bestT3 = scoreNpcPosition(npc.col, npc.row, player, wMin, wMax, preferredRange)

            for _, dir in ipairs(directions) do
                local cell = HexMovement.ValidateStep(state.map, npc.col, npc.row, dir)
                if cell and not CombatSystem.GetLivingActorAt(state, cell.col, cell.row) then
                    local t1, t2, t3 = scoreNpcPosition(cell.col, cell.row, player, wMin, wMax, preferredRange)
                    if isStrictlyBetterScore(t1, t2, t3, bestT1, bestT2, bestT3) then
                        bestT1, bestT2, bestT3 = t1, t2, t3
                        bestCell = cell
                        bestDir = dir
                    end
                end
            end

            if bestCell ~= nil then
                npc.col = bestCell.col
                npc.row = bestCell.row
                events[#events + 1] = {
                    type = "moved",
                    actorId = npc.id,
                    col = npc.col,
                    row = npc.row,
                    direction = bestDir,
                    isPlayer = false,
                }
            end
        end
    end

    return events
end

return CombatSystem
