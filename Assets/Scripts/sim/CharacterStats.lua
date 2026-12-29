-- Character base attributes, derived stats, progression (XP/levels) and per-turn recovery.
-- Pure module: no O3DE APIs, no globals, no mutable module-level state, no math.random.
-- Player and NPCs.txt rules implemented here:
--   * Four base attributes (always lowercase keys): "strength", "dexterity", "intelligence", "constitution".
--   * Derived stats are ALWAYS recomputed from scratch from effective base attributes (baseAttributes +
--     attributeModifiers) plus passive ability modifiers. Derived values are never incremented by deltas.
--   * Strength:     max weight = Str * 20, contributes Str * 2 to max HP (Con * 5 + Str * 2),
--                   melee damage bonus = floor(Str * MELEE_STR_SCALE).
--   * Dexterity:    evasion chance = min(EVASION_CAP, Dex * EVASION_PER_DEX) (attack dodge probability in [0, 1]),
--                   casted ability bonus = Dex * DEX_CAST_PERCENT_PER_POINT (+% damage on abilities cast by
--                   the character: active and sustained abilities, not basic weapon attacks).
--   * Intelligence: max energy = Int * 3, energy regen per turn = Int / 3, spell damage bonus =
--                   floor(Int * SPELL_INT_SCALE), mental resistance from Int = min(100, Int * MENTAL_RESIST_PER_INT).
--                   Total mental resistance = min(100, mentalResistFromInt + passive Mental resistance)
--                   (iron_skin excludes Mental so it never adds to this; balanced_mind and versatile_blessing do).
--   * Constitution: max HP = Con * 5 + Str * 2, HP regen per turn = Con / 2.
--   * Killing monsters grants XP (CombatSystem rewards kills); each level grants +1 attribute point and
--     +1 ability point via AbilitySystem.GrantLevels (Classes.Progression). Character levels above 150 are
--     fully supported: XP step cost is quadratic in (level - 1) using plain Lua doubles (no 32-bit overflow).
--
-- Character table ("char"): owned and mutated by the caller / simulation.
--   id                 : number, unique actor id inside a simulation state
--   isPlayer           : boolean, true for the player character
--   faction            : string, "player" or "enemy" (used for targeting / AoE friend-foe filtering)
--   kind               : "player" or "npc"
--   name               : string, display name
--   classId            : string class id for players, nil for NPCs (NPCs have a type, never a class)
--   npcType            : string npc type id from data/NpcTypes.lua for NPCs, nil for players
--   baseAttributes     : table { strength, dexterity, intelligence, constitution }
--   attributeModifiers : table { strength, dexterity, intelligence, constitution } (buff/debuff deltas, default 0)
--   derived            : table of derived stats produced by Recalculate (maxHp, hpRegen, maxEnergy, energyRegen,
--                        maxWeight, maxCarryWeight, meleeBonus, spellBonus, evasionChance, castBonusPercent,
--                        mentalResistFromInt, mentalResist, effectiveStrength, effectiveDexterity,
--                        effectiveIntelligence, effectiveConstitution)
--   hp, energy, ammo   : current resource values (ammo pool is finite but generous; basic attacks cost 0 ammo)
--   xp                 : number, XP accumulated inside the CURRENT level (0 <= xp < GetXpForNextLevel(level))
--   xpReward           : number, XP granted to the player when this character dies (NPCs only)
--   sheet              : AbilitySystem ability sheet (sheet.level is the single source of truth for level,
--                        sheet.abilityPoints and sheet.attributePoints are the unspent point pools)
--   weapon             : shallow copy of the equipped weapon profile
--   statuses           : array of status instances { status, turnsLeft, damagePerTurn }
--   statusSources      : map { [statusId] = sourceActorId } of who applied each active status
--   sustained          : map { [abilityId] = true } of active sustained abilities
--   barriers           : array of { id = abilityId, amount = absorbPoints } damage-absorb pools
--   hpRegenAcc         : fractional HP regeneration carried over to the next turn (only built up below max HP)
--   energyRegenAcc     : fractional energy regeneration carried over (only built up below max energy)
--   turnLock           : table or nil { canAct, canMove, canAttack } snapshot taken before turn-start status ticks
--                        (so "can't act for N turns" skips exactly N full turns of that character)
--   lastDamagedBy      : actorId or nil of the last actor that damaged this character or applied damaging status
--   engagedByPlayer    : boolean, true once the player dealt damage to or applied a status on this character
--   alive              : boolean, false once dead
--   xpGranted          : boolean, true once kill XP for this character has been granted (never granted twice)
--   col, row           : current hex grid position (maintained by TurnSimulator)

local Classes = require("Assets.Scripts.data.Classes")
local NpcTypes = require("Assets.Scripts.data.NpcTypes")
local AbilitySystem = require("Assets.Scripts.sim.AbilitySystem")

local CharacterStats = {}

-- Numeric tunables (constants, not tables, so nothing mutable lives at module scope).
CharacterStats.MELEE_STR_SCALE = 0.5           -- Melee damage bonus per point of Strength (tunable default)
CharacterStats.SPELL_INT_SCALE = 0.5           -- Spell damage bonus per point of Intelligence (tunable default)
CharacterStats.EVASION_PER_DEX = 0.01          -- Attack evasion probability per point of Dexterity (1% per Dex)
CharacterStats.EVASION_CAP = 0.5               -- Maximum evasion probability (50% cap, tunable default)
CharacterStats.DEX_CAST_PERCENT_PER_POINT = 0.25 -- +% damage on casted abilities per point of Dexterity (tunable)
CharacterStats.MENTAL_RESIST_PER_INT = 1.0     -- % mental resistance per point of Intelligence (tunable default)
CharacterStats.DEFAULT_PLAYER_AMMO = 999       -- Generous player ammo pool until item/loot ammo is implemented
CharacterStats.DEFAULT_NPC_AMMO = 100          -- Generous NPC ammo pool (NPC basic attacks cost 0 ammo)
CharacterStats.REGEN_EPSILON = 1e-9            -- Float tolerance for fractional per-turn regeneration accumulators

--- Returns whether key is one of the four canonical lowercase base attribute names.
-- @param key any: candidate key
-- @return boolean: true for "strength", "dexterity", "intelligence" or "constitution"
local function isAttributeKey(key)
    return key == "strength" or key == "dexterity" or key == "intelligence" or key == "constitution"
end

--- Shallow-copies a table of string keys to numeric values (attributes or weapon profiles).
-- @param source table: source map to copy
-- @return table: new table with the same keys and values (nested values are not deep-copied)
local function shallowCopy(source)
    local copy = {}
    for key, value in pairs(source or {}) do
        copy[key] = value
    end
    return copy
end

--- Effective value of a single attribute: max(1, floor(base + modifier)).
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
function CharacterStats.GetEffectiveAttributes(char)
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
-- @return table: the new char.derived table
function CharacterStats.Recalculate(char)
    local oldMaxHp = char.derived and char.derived.maxHp or nil
    local oldMaxEnergy = char.derived and char.derived.maxEnergy or nil

    local eff = CharacterStats.GetEffectiveAttributes(char)
    local str, dex, intel, con = eff.strength, eff.dexterity, eff.intelligence, eff.constitution
    local passive = AbilitySystem.GetPassiveModifiers(char.sheet)
    local passiveMental = passive.resistances.Mental or 0

    -- Fresh table built from formulas: derived stats never accumulate across calls.
    local derived = {
        effectiveStrength = str,
        effectiveDexterity = dex,
        effectiveIntelligence = intel,
        effectiveConstitution = con,
        maxHp = math.max(1, math.floor(con * 5 + str * 2)),
        hpRegen = con / 2, -- Exact Con / 2 HP per turn (fractional part accumulates in hpRegenAcc)
        maxEnergy = math.max(0, math.floor(intel * 3)),
        energyRegen = intel / 3, -- Exact Int / 3 energy per turn (fractional part accumulates in energyRegenAcc)
        maxWeight = math.floor(str * 20), -- Strength rule: max carry weight = Str * 20
        meleeBonus = math.floor(str * CharacterStats.MELEE_STR_SCALE),
        spellBonus = math.floor(intel * CharacterStats.SPELL_INT_SCALE),
        evasionChance = math.max(0.0, math.min(CharacterStats.EVASION_CAP, dex * CharacterStats.EVASION_PER_DEX)),
        castBonusPercent = math.max(0.0, dex * CharacterStats.DEX_CAST_PERCENT_PER_POINT),
        mentalResistFromInt = math.max(0.0, math.min(100.0, intel * CharacterStats.MENTAL_RESIST_PER_INT)),
    }
    derived.maxCarryWeight = derived.maxWeight
    derived.mentalResist = math.max(0.0, math.min(100.0, derived.mentalResistFromInt + passiveMental))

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

--- Builds the shared bookkeeping fields for a fresh character instance.
-- @param id number: unique actor id
-- @param isPlayer boolean: true for the player, false for an NPC
-- @param faction string: faction identifier ("player" or "enemy")
-- @param col number: initial grid column
-- @param row number: initial grid row
-- @param ammo number: initial ammunition pool
-- @return table: partial character table (baseAttributes, sheet, weapon, derived filled by the caller)
local function buildBaseCharacter(id, isPlayer, faction, col, row, ammo)
    return {
        id = id,
        isPlayer = isPlayer,
        faction = faction,
        kind = isPlayer and "player" or "npc",
        col = col,
        row = row,
        ammo = ammo,
        xp = 0,
        xpReward = 0,
        attributeModifiers = { strength = 0, dexterity = 0, intelligence = 0, constitution = 0 },
        statuses = {},
        statusSources = {},
        sustained = {},
        barriers = {},
        hpRegenAcc = 0.0,
        energyRegenAcc = 0.0,
        turnLock = nil,
        lastDamagedBy = nil,
        engagedByPlayer = false,
        alive = true,
        xpGranted = false,
    }
end

--- Creates a player character with a class from data/Classes.lua (Player and NPCs.txt).
-- The class grants its starting abilities at level 1 and its unlockable abilities at level 0, and sets
-- the player's starting attributes and default weapon.
-- @param opts table or nil: optional fields:
--   id (number, default 1), classId (string, default "mage"), faction (string, default "player"),
--   col (number, default 0), row (number, default 0), ammo (number, default CharacterStats.DEFAULT_PLAYER_AMMO)
-- @return table or nil, string or nil: new player character, or nil plus error message on invalid classId
function CharacterStats.CreatePlayer(opts)
    local options = opts or {}
    local classId = options.classId or "mage"
    local classDef = Classes[classId]
    if not classDef then
        return nil, "Unknown class id: " .. tostring(classId)
    end

    local sheet, err = AbilitySystem.CreateForClass(classId)
    if not sheet then
        return nil, err
    end

    local char = buildBaseCharacter(
        options.id or 1,
        true,
        options.faction or "player",
        options.col or 0,
        options.row or 0,
        options.ammo or CharacterStats.DEFAULT_PLAYER_AMMO
    )
    char.name = classDef.name
    char.classId = classId
    char.npcType = nil -- Players have a class, never an NPC type
    char.baseAttributes = shallowCopy(classDef.baseAttributes)
    char.weapon = shallowCopy(classDef.defaultWeapon)
    char.sheet = sheet

    CharacterStats.Recalculate(char)
    return char, nil
end

--- Creates a classless NPC character of a type from data/NpcTypes.lua (Player and NPCs.txt).
-- NPCs have no class (classId == nil, sheet.classId == nil), a type (npcType) and EXACTLY the ability
-- levels declared by their type. Attributes come from NpcTypes.baseAttributes (not from level ups), and
-- unspent point pools are zeroed after applying startingLevel - 1 levels.
-- @param opts table: fields:
--   npcType (string, required key of NpcTypes, e.g. "spiky" or "mindkicker"),
--   id (number, default 2), faction (string, default "enemy"),
--   col (number, default 0), row (number, default 0), ammo (number, default CharacterStats.DEFAULT_NPC_AMMO)
-- @return table or nil, string or nil: new NPC character, or nil plus error message on invalid npcType
function CharacterStats.CreateNpc(opts)
    local options = opts or {}
    local npcType = options.npcType
    local typeDef = npcType and NpcTypes[npcType] or nil
    if not typeDef then
        return nil, "Unknown npc type: " .. tostring(npcType)
    end

    local sheet, err = AbilitySystem.CreateForAbilitySet(typeDef.abilities, 0)
    if not sheet then
        return nil, err
    end

    local startingLevel = typeDef.startingLevel or 1
    if startingLevel > 1 then
        AbilitySystem.GrantLevels(sheet, startingLevel - 1)
        -- NPC stats and ability levels are fixed by NpcTypes, not by character-level point pools.
        sheet.attributePoints = 0
        sheet.abilityPoints = 0
    end

    local char = buildBaseCharacter(
        options.id or 2,
        false,
        options.faction or "enemy",
        options.col or 0,
        options.row or 0,
        options.ammo or CharacterStats.DEFAULT_NPC_AMMO
    )
    char.name = typeDef.name
    char.classId = nil -- NPCs do not have a class (Player and NPCs.txt)
    char.npcType = npcType
    char.baseAttributes = shallowCopy(typeDef.baseAttributes)
    char.weapon = shallowCopy(typeDef.weapon)
    char.sheet = sheet
    char.xpReward = typeDef.xpReward or 0

    CharacterStats.Recalculate(char)
    return char, nil
end

--- Spends one unspent attribute point to permanently raise a base attribute by 1 and recalculates derived stats.
-- Free action in terms of turns (does not consume a turn; TurnSimulator reports consumedTurn = false).
-- @param char table: character spending the point
-- @param attributeKey string: lowercase key ("strength", "dexterity", "intelligence", "constitution")
-- @return boolean, string or nil: true on success, otherwise false plus a reason string
function CharacterStats.SpendAttributePoint(char, attributeKey)
    if not char or not char.sheet or not char.baseAttributes then
        return false, "Invalid character"
    end
    if not isAttributeKey(attributeKey) then
        return false, "Unknown base attribute: " .. tostring(attributeKey)
    end
    if (char.sheet.attributePoints or 0) < 1 then
        return false, "Not enough attribute points"
    end

    char.sheet.attributePoints = char.sheet.attributePoints - 1
    char.baseAttributes[attributeKey] = char.baseAttributes[attributeKey] + 1
    CharacterStats.Recalculate(char)
    return true, nil
end

--- Spends ability points to unlock a level 0 ability to level 1 or raise a learned ability by 1 level.
-- Delegates to AbilitySystem.ImproveAbility and recalculates derived stats (passive resistances can change
-- derived mental resistance, e.g. balanced_mind). Free action in terms of turns.
-- @param char table: character spending ability points
-- @param abilityId string: ability id in the character's sheet (belongs to its set)
-- @return boolean, string or nil: true on success, otherwise false plus a reason string
function CharacterStats.SpendAbilityPoint(char, abilityId)
    if not char or not char.sheet then
        return false, "Invalid character"
    end
    local ok, reason = AbilitySystem.ImproveAbility(char.sheet, abilityId)
    if not ok then
        return false, reason
    end
    CharacterStats.Recalculate(char)
    return true, nil
end

--- XP required to advance from character level to level + 1.
-- Formula: xpBase + xpLinear*(level - 1) + xpQuadratic*(level - 1)^2 (from Classes.Progression).
-- Quadratic in Lua doubles (~1e15 before precision loss), so levels far above 150 never overflow.
-- @param level number: current character level (>= 1)
-- @return number: XP cost of that level step
function CharacterStats.GetXpForNextLevel(level)
    local progression = Classes.Progression
    -- Use Lua doubles (not integers) so n * n can never wrap around even at astronomically high levels.
    local n = math.max(0.0, math.floor(((level or 1) - 1)) + 0.0)
    return progression.xpBase + progression.xpLinear * n + progression.xpQuadratic * n * n
end

--- XP still needed for char to reach its next character level (0 if already at maxCharacterLevel).
-- @param char table: character table (uses sheet.level and char.xp)
-- @return number: remaining XP to next level
function CharacterStats.GetXpToNextLevel(char)
    local progression = Classes.Progression
    local level = (char.sheet and char.sheet.level) or 1
    if progression.maxCharacterLevel > 0 and level >= progression.maxCharacterLevel then
        return 0
    end
    return math.max(0, CharacterStats.GetXpForNextLevel(level) - (char.xp or 0))
end

--- Grants experience points to a character, leveling it up once per threshold crossed.
-- Each gained level calls AbilitySystem.GrantLevels once with the total level count, granting +1 attribute
-- point and +1 ability point per level (Classes.Progression) without changing learned ability levels.
-- Respects Classes.Progression.maxCharacterLevel when > 0 (sets xp to 0 at the cap).
-- @param char table: character receiving XP
-- @param amount number: positive XP amount to add
-- @return number: number of character levels gained (0 if none)
function CharacterStats.GrantExperience(char, amount)
    if not char or not char.sheet or type(amount) ~= "number" or amount <= 0 then
        return 0
    end

    local progression = Classes.Progression
    char.xp = (char.xp or 0) + amount
    local levelsGained = 0
    local currentLevel = char.sheet.level

    -- Advance currentLevel on every step: char.sheet.level is only updated once after the loop by GrantLevels.
    while true do
        if progression.maxCharacterLevel > 0 and currentLevel >= progression.maxCharacterLevel then
            char.xp = 0
            break
        end
        local cost = CharacterStats.GetXpForNextLevel(currentLevel)
        if char.xp >= cost then
            char.xp = char.xp - cost
            currentLevel = currentLevel + 1
            levelsGained = levelsGained + 1
        else
            break
        end
    end

    if levelsGained > 0 then
        AbilitySystem.GrantLevels(char.sheet, levelsGained)
    end
    return levelsGained
end

--- Returns whether a sustained ability is currently active on a character.
-- @param char table: character table
-- @param abilityId string: sustained ability id (e.g. "arcane_shield", "energetic_aura")
-- @return boolean: true when active
function CharacterStats.IsSustainedActive(char, abilityId)
    return char ~= nil and char.sustained ~= nil and char.sustained[abilityId] == true
end

--- Stops a sustained ability and removes every barrier belonging to it.
-- @param char table: character whose sustained ability stops
-- @param abilityId string: sustained ability id to stop
-- @return boolean: true if the ability was active and is now stopped, false if it was not active
function CharacterStats.StopSustained(char, abilityId)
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

--- Processes start-of-turn upkeep, status ticks (DoT and duration decrement) and HP/energy regeneration.
-- Order: (1) sustained ability upkeep sorted alphabetically by ability id; (2) status tick and expiry via
-- AbilitySystem.AdvanceStatuses (expired statuses lose their statusSources entry); (3) HP and energy regen
-- using fractional accumulators (only accumulate while below maximum). Stops immediately if the character
-- dies from status damage. Deterministic: no pairs() iteration affects event order.
-- @param char table: character whose turn is starting (mutated in place)
-- @return table: ordered array of event tables (sustainToggled, damaged, died, regenerated)
function CharacterStats.AdvanceTurnStart(char)
    local events = {}
    if not char or not char.alive then
        return events
    end

    -- 1. Sustained ability upkeep in deterministic alphabetical order.
    local sustainedIds = {}
    for abilityId, active in pairs(char.sustained or {}) do
        if active == true then
            sustainedIds[#sustainedIds + 1] = abilityId
        end
    end
    table.sort(sustainedIds)

    for _, abilityId in ipairs(sustainedIds) do
        local upkeep = AbilitySystem.GetSustainedUpkeep(char.sheet, abilityId)
        if char.energy >= upkeep then
            char.energy = char.energy - upkeep
        else
            CharacterStats.StopSustained(char, abilityId)
            events[#events + 1] = {
                type = "sustainToggled",
                actorId = char.id,
                abilityId = abilityId,
                active = false,
                reason = "upkeep",
            }
        end
    end

    -- 2. Advance statuses (bleeding damage, duration countdown, expiry).
    local remaining, hpLoss = AbilitySystem.AdvanceStatuses(char.statuses)
    char.statuses = remaining

    local present = {}
    for _, entry in ipairs(remaining) do
        present[entry.status] = true
    end
    -- Removing absent keys from statusSources does not depend on iteration order.
    for statusId in pairs(char.statusSources or {}) do
        if not present[statusId] then
            char.statusSources[statusId] = nil
        end
    end

    if hpLoss > 0 then
        local actualLoss = math.max(0, math.min(char.hp, hpLoss))
        char.hp = math.max(0, char.hp - hpLoss)
        events[#events + 1] = {
            type = "damaged",
            actorId = char.id,
            sourceId = char.lastDamagedBy,
            amount = actualLoss,
            absorbed = 0,
            hpLeft = math.max(0, char.hp),
            damageType = "Physical",
            cause = "status",
        }

        if char.hp <= 0 then
            char.alive = false
            char.sustained = {}
            char.barriers = {}
            char.statuses = {}
            char.statusSources = {}
            events[#events + 1] = {
                type = "died",
                actorId = char.id,
                killerId = char.lastDamagedBy,
                cause = "status",
            }
            return events
        end
    end

    -- 3. Regeneration (fractional accumulators only while below maximum).
    local derived = char.derived
    local hpGained = 0
    local energyGained = 0

    if char.hp < derived.maxHp then
        char.hpRegenAcc = (char.hpRegenAcc or 0.0) + derived.hpRegen
        local wholeHp = math.floor(char.hpRegenAcc + CharacterStats.REGEN_EPSILON)
        if wholeHp > 0 then
            hpGained = math.min(wholeHp, derived.maxHp - char.hp)
            char.hp = char.hp + hpGained
            char.hpRegenAcc = char.hpRegenAcc - hpGained
        end
    else
        char.hpRegenAcc = 0.0
    end

    if char.energy < derived.maxEnergy then
        char.energyRegenAcc = (char.energyRegenAcc or 0.0) + derived.energyRegen
        local wholeEnergy = math.floor(char.energyRegenAcc + CharacterStats.REGEN_EPSILON)
        if wholeEnergy > 0 then
            energyGained = math.min(wholeEnergy, derived.maxEnergy - char.energy)
            char.energy = char.energy + energyGained
            char.energyRegenAcc = char.energyRegenAcc - energyGained
        end
    else
        char.energyRegenAcc = 0.0
    end

    if hpGained > 0 or energyGained > 0 then
        events[#events + 1] = {
            type = "regenerated",
            actorId = char.id,
            hp = hpGained,
            energy = energyGained,
        }
    end

    return events
end

return CharacterStats
