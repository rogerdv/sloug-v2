-- Shared stat calculations. Callers supply equipment effects to keep the asset preload graph acyclic.
local AbilitySystem = require("Assets.Scripts.sim.AbilitySystem")
local DerivedStats = {}

DerivedStats.MELEE_STR_SCALE = 0.5           -- Melee damage bonus per point of Strength (tunable default)
DerivedStats.SPELL_INT_SCALE = 0.5           -- Spell damage bonus per point of Intelligence (tunable default)
DerivedStats.EVASION_PER_DEX = 0.01          -- Attack evasion probability per point of Dexterity (1% per Dex)
DerivedStats.EVASION_CAP = 0.5               -- Maximum evasion probability (50% cap, tunable default)
DerivedStats.DEX_CAST_PERCENT_PER_POINT = 0.25 -- +% damage on casted abilities per point of Dexterity (tunable)
DerivedStats.MENTAL_RESIST_PER_INT = 1.0     -- % mental resistance per point of Intelligence (tunable default)

--- Effective value of a single attribute: max(1, floor(base + modifier)).
-- This helper covers base attributes and temporary modifiers only; equipment attribute bonuses
-- are added by Recalculate and ItemSystem.GetEffectiveAttribute.
-- @param char table: character table with baseAttributes and attributeModifiers
-- @param key string: lowercase attribute key
-- @return number: effective integer attribute value (at least 1)
local function effectiveAttribute(char, key)
    local base = (char.baseAttributes and char.baseAttributes[key]) or 1
    local modifier = (char.attributeModifiers and char.attributeModifiers[key]) or 0
    return math.max(1, math.floor(base + modifier))
end

--- Computes the four effective attributes (baseAttributes + attributeModifiers, minimum 1, integer).
-- @param char table: character table
-- @return table: new table { strength, dexterity, intelligence, constitution }
function DerivedStats.GetEffectiveAttributes(char)
    return {
        strength = effectiveAttribute(char, "strength"),
        dexterity = effectiveAttribute(char, "dexterity"),
        intelligence = effectiveAttribute(char, "intelligence"),
        constitution = effectiveAttribute(char, "constitution"),
    }
end

--- Recomputes every derived stat from scratch from effective attributes and learned passives.
-- Never accumulates onto previous derived values. Adjusts current hp/energy by the max delta when maxima
-- change (raising Constitution heals by the added max HP; lowering it never kills a living character).
-- On the first call (no previous derived table), hp and energy are filled to their maxima.
-- @param char table: character table to update (char.derived, char.hp and char.energy are replaced)
-- @param itemSummary table: modifiers from equipped items
-- @param sheet table: ability sheet including item skill bonuses
-- @return table: the new char.derived table
function DerivedStats.Recalculate(char, itemSummary, sheet)
    local oldMaxHp = char.derived and char.derived.maxHp or nil
    local oldMaxEnergy = char.derived and char.derived.maxEnergy or nil

    -- Equipment and item bonuses (Docs/Item system.txt) contribute attribute and derived stat deltas.
    local itemAttrs = itemSummary.attributes or {}
    local itemStats = itemSummary.stats or {}

    local eff = DerivedStats.GetEffectiveAttributes(char)
    local str = math.max(1, math.floor(eff.strength + (itemAttrs.strength or 0)))
    local dex = math.max(1, math.floor(eff.dexterity + (itemAttrs.dexterity or 0)))
    local intel = math.max(1, math.floor(eff.intelligence + (itemAttrs.intelligence or 0)))
    local con = math.max(1, math.floor(eff.constitution + (itemAttrs.constitution or 0)))
    local passive = AbilitySystem.GetPassiveModifiers(sheet)
    local passiveMental = passive.resistances.Mental or 0
    local itemResistances = itemSummary.totalResistances or {}

    -- Fresh table built from formulas: derived stats never accumulate across calls.
    local derived = {
        effectiveStrength = str,
        effectiveDexterity = dex,
        effectiveIntelligence = intel,
        effectiveConstitution = con,
        maxHp = math.max(1, math.floor(con * 5 + str * 2 + (itemStats.maxHp or 0))),
        hpRegen = con / 2 + (itemStats.hpRegen or 0), -- Fractional part accumulates in hpRegenAcc
        maxEnergy = math.max(0, math.floor(intel * 3 + (itemStats.maxEnergy or 0))),
        energyRegen = intel / 3 + (itemStats.energyRegen or 0),
        maxWeight = math.floor(str * 20), -- Strength rule: max carry weight = Str * 20
        meleeBonus = math.floor(str * DerivedStats.MELEE_STR_SCALE) + (itemStats.meleeBonus or 0),
        spellBonus = math.floor(intel * DerivedStats.SPELL_INT_SCALE) + (itemStats.spellBonus or 0),
        evasionChance = math.max(0.0, math.min(DerivedStats.EVASION_CAP,
            dex * DerivedStats.EVASION_PER_DEX + (itemStats.evasionChance or 0))),
        castBonusPercent = math.max(0.0,
            dex * DerivedStats.DEX_CAST_PERCENT_PER_POINT + (itemStats.castBonusPercent or 0)),
        mentalResistFromInt = math.max(0.0, math.min(100.0, intel * DerivedStats.MENTAL_RESIST_PER_INT)),
        itemResistances = itemResistances,
    }
    derived.maxCarryWeight = derived.maxWeight
    derived.mentalResist = math.max(0.0, math.min(100.0,
        derived.mentalResistFromInt + passiveMental + (itemResistances.Mental or 0)))

    char.derived = derived

    if oldMaxHp == nil then
        char.hp = derived.maxHp
    elseif (char.hp or 0) > 0 then
        char.hp = math.min(derived.maxHp, math.max(1, char.hp + (derived.maxHp - oldMaxHp)))
    else
        char.hp = math.min(char.hp or 0, derived.maxHp)
    end

    if oldMaxEnergy == nil then
        char.energy = derived.maxEnergy
    else
        char.energy = math.min(derived.maxEnergy, math.max(0.0, (char.energy or 0) + (derived.maxEnergy - oldMaxEnergy)))
    end

    return derived
end

--- Stops a sustained ability and removes every barrier belonging to it.
-- @param char table: character whose sustained ability stops
-- @param abilityId string: sustained ability id to stop
-- @return boolean: true if the ability was active and is now stopped, false if it was not active
function DerivedStats.StopSustained(char, abilityId)
    if not char or not char.sustained then
        return false
    end
    local wasActive = char.sustained[abilityId] == true
    char.sustained[abilityId] = nil

    if char.barriers then
        local remaining = {}
        for _, barrier in ipairs(char.barriers) do
            if barrier.id ~= abilityId then
                remaining[#remaining + 1] = barrier
            end
        end
        char.barriers = remaining
    end

    return wasActive
end

return DerivedStats
