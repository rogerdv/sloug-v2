-- Pure ability and class progression logic (Ability system.txt, Classes.txt, Player and NPCs.txt).
-- Pure module: no O3DE APIs, no globals, no module-level mutable state, no math.random.
-- Uses caller-supplied Rng streams (sim/Rng.lua) for any random roll (e.g. Burst bullet misfires).
--
-- All tables created or consumed by this module are documented below.
--
-- Ability sheet ("sheet"): mutable state owned by the caller, created by CreateForClass or CreateForAbilitySet.
--   classId        : string class id from data/Classes.lua, or nil for classless NPCs (Player and NPCs.txt:
--                    "NPCs have no class, but they have a type... they have a set of abilities with its levels")
--   level          : number, integer character level (starts at 1)
--   abilityPoints  : number, unspent ability points available to unlock or improve abilities
--   attributePoints: number, unspent attribute points earned on level up (Player and NPCs.txt)
--   levels         : map { [abilityId] = integer level } of the abilities in this character's set.
--                    level 0 = in the character's ability set but still locked (costs ability points to unlock);
--                    level >= 1 = learned ability level. Abilities not present as keys in levels do not belong
--                    to this character and cannot be unlocked or cast through this sheet.
--
-- Usage context ("context"): optional table passed to CanUseAbility. Any field omitted (nil) skips that check.
--   energy            : number, current energy points available to the caster
--   ammo              : number, ammunition units available to the caster
--   weaponMinRange    : number, equipped weapon minimum range in tiles (used when ability range is weapon-bound)
--   weaponMaxRange    : number, equipped weapon maximum range in tiles (used when ability range is weapon-bound)
--   targetDistance    : number, hex tile distance (GridCoordinates.Distance) to the target unit or location
--   isSustainedActive : boolean, true when this sustained ability is already active (toggling it off is free)
--
-- Evaluated effect (new table returned by GetEffectValue / GetEffects / RollEffects):
--   type : effect kind copied from the definition ("damage", "status", "armorBonus", "resistance", "damageBonus", "barrier")
--   Fields by type:
--     "damage"      : damageType (string; "weapon" means inherit equipped weapon/ammo damage types, otherwise a
--                     DamageTypes id), unit ("percent" = % of weapon damage, "flat" = base damage points),
--                     amount (number, scaled damage or percent for this level), failChance (number in [0, 1],
--                     probability this hit fails, ready for Rng:Chance)
--     "status"      : status (string: "bleeding", "blind", "paralyzed"), duration (integer turns >= 1),
--                     damagePerTurn (number, HP lost per turn tick, 0 for non-damaging statuses)
--     "armorBonus"  : armorTypes (new array of strings: "cuirass", "mail", "plate", "clothes", "leather"),
--                     bonusPercent (number, % increase to armor protection for those armor categories)
--     "resistance"  : damageTypes (new array of DamageTypes ids), resistancePercent (number, % damage resistance)
--     "damageBonus" : scope (string: "all", "firearms", "wands", "bareHand"), bonusPercent (number, % damage increase)
--     "barrier"     : amount (number, damage points the sustained barrier absorbs at this level)
--
-- Status instance (entries of the caller-owned statusList arrays used by the status helpers):
--   status        : string status id ("bleeding", "blind", "paralyzed")
--   turnsLeft     : number, remaining turns before the status expires
--   damagePerTurn : number, HP lost each time statuses advance a turn (0 for non-damaging statuses)

local Abilities = require("Assets.Scripts.data.Abilities")
local Classes = require("Assets.Scripts.data.Classes")
local DamageTypes = require("Assets.Scripts.data.DamageTypes")

local AbilitySystem = {}

--- Returns true if value is a non-empty string.
-- @param value any: value to test
-- @return boolean: true when value is a string with length > 0
local function isNonEmptyString(value)
    return type(value) == "string" and value ~= ""
end

--- Returns true if list (array part) contains value.
-- @param list table: array to search with ipairs
-- @param value any: value to find
-- @return boolean: true when found
local function contains(list, value)
    for _, item in ipairs(list) do
        if item == value then
            return true
        end
    end
    return false
end

--- Creates a shallow copy of an array part.
-- @param list table: source array
-- @return table: new array with the same ordered elements
local function copyArray(list)
    local result = {}
    for index, item in ipairs(list) do
        result[index] = item
    end
    return result
end

--- Returns true if value is a non-negative integer.
-- @param value any: value to test
-- @return boolean: true for integers >= 0
local function isNonNegativeInteger(value)
    return type(value) == "number" and value >= 0 and value % 1 == 0
end

--- Checks whether a string is one of the canonical damage type ids.
-- @param damageTypeId string: candidate damage type id
-- @return boolean: true when present in DamageTypes.List
function AbilitySystem.IsDamageTypeId(damageTypeId)
    return isNonEmptyString(damageTypeId) and contains(DamageTypes.List, damageTypeId)
end

--- Looks up an ability definition by id.
-- @param abilityId string: key in data/Abilities.lua
-- @return table or nil: read-only ability definition, or nil if unknown
function AbilitySystem.GetAbility(abilityId)
    if not isNonEmptyString(abilityId) then
        return nil
    end
    return Abilities[abilityId]
end

--- Looks up a class definition by id.
-- @param classId string: key in data/Classes.lua
-- @return table or nil: read-only class definition, or nil if unknown
function AbilitySystem.GetClass(classId)
    if not isNonEmptyString(classId) then
        return nil
    end
    return Classes[classId]
end

--- Builds the ordered list of all ability ids belonging to a class.
-- Starting abilities come first, then unlockable abilities (deterministic order, never pairs order).
-- @param classId string: key in data/Classes.lua
-- @return table or nil: new array of ability ids, or nil if classId is not a valid class
function AbilitySystem.GetClassAbilityIds(classId)
    local classDef = AbilitySystem.GetClass(classId)
    if not classDef then
        return nil
    end
    local result = {}
    for _, id in ipairs(classDef.startingAbilities) do
        result[#result + 1] = id
    end
    for _, id in ipairs(classDef.unlockableAbilities) do
        result[#result + 1] = id
    end
    return result
end

--- Creates a level 1 ability sheet for a player who chose a class (Classes.txt).
-- Abilities in class.startingAbilities start at level 1; abilities in class.unlockableAbilities start at level 0.
-- @param classId string: class id from data/Classes.lua ("soldier", "mage", "monk", "priest", "illusionist")
-- @return table or nil, string or nil: new ability sheet, or nil plus error message when classId is invalid
function AbilitySystem.CreateForClass(classId)
    local classDef = AbilitySystem.GetClass(classId)
    if not classDef then
        return nil, "Unknown class id: " .. tostring(classId)
    end

    local levels = {}
    for _, id in ipairs(classDef.startingAbilities) do
        levels[id] = 1
    end
    for _, id in ipairs(classDef.unlockableAbilities) do
        levels[id] = 0
    end

    return {
        classId = classId, -- Chosen class id (Classes.txt: "The player chooses a class when starting the game")
        level = 1, -- Character level starts at 1
        abilityPoints = Classes.Progression.startingAbilityPoints, -- Unspent ability points
        attributePoints = Classes.Progression.startingAttributePoints, -- Unspent attribute points
        levels = levels, -- Map abilityId -> current level (0 = locked)
    }, nil
end

--- Creates an ability sheet for a classless NPC or custom ability set (Player and NPCs.txt line 18).
-- @param abilities table: either an ordered array of ability ids (each starts at level 1) or a map { [abilityId] = level }
-- @param abilityPoints number or nil: starting unspent ability points (default 0 for NPCs)
-- @return table or nil, string or nil: new ability sheet (classId = nil), or nil plus error message on invalid input
function AbilitySystem.CreateForAbilitySet(abilities, abilityPoints)
    if type(abilities) ~= "table" then
        return nil, "abilities must be an array of ability ids or a map of abilityId -> level"
    end

    local levels = {}
    local count = 0
    for id, level in pairs(abilities) do
        local abilityId, abilityLevel
        if type(id) == "number" then
            -- Array form: entry value is the ability id and each ability starts at level 1.
            abilityId = level
            abilityLevel = 1
        else
            -- Map form: key is the ability id and value is its starting level.
            abilityId = id
            abilityLevel = level
        end

        if not isNonEmptyString(abilityId) or not Abilities[abilityId] then
            return nil, "Unknown ability id: " .. tostring(abilityId)
        end
        if not isNonNegativeInteger(abilityLevel) then
            return nil, "Ability level must be a non-negative integer for " .. tostring(abilityId)
        end
        levels[abilityId] = abilityLevel
        count = count + 1
    end

    if count == 0 then
        return nil, "abilities must define at least one ability"
    end
    if abilityPoints ~= nil and (type(abilityPoints) ~= "number" or abilityPoints < 0) then
        return nil, "abilityPoints must be a non-negative number"
    end

    return {
        classId = nil, -- Classless set (NPC type or custom build)
        level = 1, -- Character level starts at 1
        abilityPoints = abilityPoints or 0, -- Unspent ability points
        attributePoints = 0, -- Unspent attribute points
        levels = levels, -- Map abilityId -> current level
    }, nil
end

--- Returns the current level of an ability in a sheet.
-- @param sheet table: ability sheet
-- @param abilityId string: ability id to query
-- @return number, boolean: level (0 when locked or outside the set) and whether the ability belongs to sheet.levels
function AbilitySystem.GetAbilityLevel(sheet, abilityId)
    if type(sheet) ~= "table" or type(sheet.levels) ~= "table" then
        return 0, false
    end
    local level = sheet.levels[abilityId]
    if level == nil then
        return 0, false
    end
    return level, true
end

--- Returns the ability point cost to unlock or improve an ability from currentLevel.
-- @param currentLevel number: current ability level in the sheet (0 means locked)
-- @return number: ability points required (unlockCost at level 0, levelUpCost otherwise)
function AbilitySystem.GetImproveCost(currentLevel)
    if currentLevel <= 0 then
        return Classes.Progression.unlockCost
    end
    return Classes.Progression.levelUpCost
end

--- Checks whether ImproveAbility can unlock or raise an ability right now.
-- @param sheet table: ability sheet
-- @param abilityId string: ability id to unlock or improve
-- @return boolean, string or nil: true if allowed, otherwise false plus a reason string
function AbilitySystem.CanImproveAbility(sheet, abilityId)
    if type(sheet) ~= "table" or type(sheet.levels) ~= "table" then
        return false, "Invalid ability sheet"
    end
    if not Abilities[abilityId] then
        return false, "Unknown ability id: " .. tostring(abilityId)
    end

    local currentLevel = sheet.levels[abilityId]
    if currentLevel == nil then
        return false, "Ability is not part of this character's ability set"
    end
    local maxLevel = Classes.Progression.maxAbilityLevel
    if maxLevel > 0 and currentLevel >= maxLevel then
        return false, "Ability is already at its maximum level"
    end

    local cost = AbilitySystem.GetImproveCost(currentLevel)
    if (sheet.abilityPoints or 0) < cost then
        return false, "Not enough ability points (requires " .. cost .. ")"
    end
    return true, nil
end

--- Spends ability points to unlock a level 0 ability to level 1 or raise a learned ability by 1 level.
-- Mutates sheet.abilityPoints and sheet.levels[abilityId].
-- @param sheet table: ability sheet to modify
-- @param abilityId string: ability id to unlock or improve
-- @return boolean, string or nil: true on success, otherwise false plus a reason string
function AbilitySystem.ImproveAbility(sheet, abilityId)
    local ok, reason = AbilitySystem.CanImproveAbility(sheet, abilityId)
    if not ok then
        return false, reason
    end

    local currentLevel = sheet.levels[abilityId]
    local cost = AbilitySystem.GetImproveCost(currentLevel)
    sheet.abilityPoints = sheet.abilityPoints - cost
    sheet.levels[abilityId] = currentLevel + 1
    return true, nil
end

--- Grants character levels and the ability/attribute points earned per level (Player and NPCs.txt line 16).
-- Mutates sheet.level, sheet.abilityPoints and sheet.attributePoints. Ability levels are NOT raised automatically.
-- @param sheet table: ability sheet to modify
-- @param levelsGained number or nil: number of character levels gained (default 1, must be a positive integer)
-- @return boolean, string or nil: true on success, otherwise false plus a reason string
function AbilitySystem.GrantLevels(sheet, levelsGained)
    if type(sheet) ~= "table" then
        return false, "Invalid ability sheet"
    end
    local gained = levelsGained or 1
    if type(gained) ~= "number" or gained <= 0 or gained % 1 ~= 0 then
        return false, "levelsGained must be a positive integer"
    end

    sheet.level = sheet.level + gained
    sheet.abilityPoints = sheet.abilityPoints + gained * Classes.Progression.abilityPointsPerLevel
    sheet.attributePoints = sheet.attributePoints + gained * Classes.Progression.attributePointsPerLevel
    return true, nil
end

--- Scales a base numeric value to a given ability level (Ability system.txt: each level improves effect in a little percent).
-- Linear formulas never overflow at levels above 150:
--   level <= 0 -> 0 (unlearned abilities provide no effect)
--   "percent"  -> base * (1 + (perLevel / 100) * (level - 1))
--   "flat"     -> base + perLevel * (level - 1)
--   "none"     -> base (unchanged at any positive level)
-- @param base number: base value at level 1
-- @param scaleMode string or nil: "percent", "flat" or "none" (defaults to "percent")
-- @param perLevel number or nil: percent of base per level ("percent") or flat units per level ("flat"); default 0
-- @param level number: ability level (must be a number; <= 0 yields 0)
-- @return number: scaled value at that level
function AbilitySystem.ScaleValue(base, scaleMode, perLevel, level)
    if level <= 0 then
        return 0
    end
    local step = perLevel or 0
    local mode = scaleMode or "percent"
    if mode == "flat" then
        return base + step * (level - 1)
    elseif mode == "none" then
        return base
    end
    return base * (1 + (step / 100) * (level - 1))
end

--- Computes the effective area radius in tiles for an ability at a given level.
-- Uses radius + floor(level / radiusStepLevels) when radiusStepLevels > 0.
-- For Energetic aura (radius 1, radiusStepLevels 5): levels 1-4 -> 1 tile, levels 5-9 -> 2 tiles, etc.
-- @param abilityId string: ability id
-- @param level number: ability level (<= 0 yields radius 0)
-- @return number: radius in tiles (0 for single-target abilities or unlearned level)
function AbilitySystem.GetRadius(abilityId, level)
    local def = Abilities[abilityId]
    if not def or level <= 0 then
        return 0
    end
    if def.radiusStepLevels and def.radiusStepLevels > 0 then
        return def.radius + math.floor(level / def.radiusStepLevels)
    end
    return def.radius
end

--- Resolves the minimum and maximum cast/use range in tiles, falling back to weapon range when ability maxRange is 0.
-- @param abilityId string: ability id
-- @param weaponMinRange number or nil: equipped weapon minimum range (default 1 when needed)
-- @param weaponMaxRange number or nil: equipped weapon maximum range (defaults to weaponMinRange when needed)
-- @return number, number: effective minimum and maximum range in tiles (0, 0 for self-targeted abilities)
function AbilitySystem.GetEffectiveRange(abilityId, weaponMinRange, weaponMaxRange)
    local def = Abilities[abilityId]
    if not def or def.targetType == "self" then
        return 0, 0
    end
    if def.maxRange > 0 then
        return def.minRange, def.maxRange
    end
    local wMin = weaponMinRange or 1
    local wMax = weaponMaxRange or wMin
    return wMin, wMax
end

--- Evaluates a single effect definition at an ability level into a new table (never mutates the definition).
-- @param effect table: effect entry from an ability's effects array
-- @param level number: ability level (must be >= 1; level <= 0 returns nil)
-- @return table or nil: evaluated effect table (shape documented in file header), or nil when level <= 0
function AbilitySystem.GetEffectValue(effect, level)
    if level <= 0 then
        return nil
    end

    local kind = effect.type
    if kind == "damage" then
        local failBase = effect.failChanceBase or 0
        local failStep = effect.failChancePerLevel or 0
        -- Percentage points of misfire chance, clamped to [0%, 100%], then converted to probability [0, 1].
        local failPercent = math.max(0, math.min(100, failBase - failStep * level))
        return {
            type = "damage", -- Effect kind
            damageType = effect.damageType, -- Damage type id or "weapon"
            unit = effect.unit, -- "percent" (% of weapon damage) or "flat" (damage points)
            amount = AbilitySystem.ScaleValue(effect.base, effect.scaleMode, effect.perLevel, level), -- Scaled amount
            failChance = failPercent / 100, -- Misfire probability in [0, 1] for Rng:Chance
        }
    elseif kind == "status" then
        local rawDuration = AbilitySystem.ScaleValue(effect.base, effect.scaleMode, effect.perLevel, level)
        return {
            type = "status", -- Effect kind
            status = effect.status, -- Status id ("bleeding", "blind", "paralyzed")
            duration = math.max(1, math.floor(rawDuration + 0.5)), -- Whole turns, never less than 1 turn when learned
            damagePerTurn = AbilitySystem.ScaleValue(effect.damagePerTurn or 0, effect.scaleMode, effect.perLevel, level), -- HP loss per turn
        }
    elseif kind == "armorBonus" then
        return {
            type = "armorBonus", -- Effect kind
            armorTypes = copyArray(effect.armorTypes), -- Armor categories boosted
            bonusPercent = AbilitySystem.ScaleValue(effect.base, effect.scaleMode, effect.perLevel, level), -- Protection % bonus
        }
    elseif kind == "resistance" then
        return {
            type = "resistance", -- Effect kind
            damageTypes = copyArray(effect.damageTypes), -- Damage types resisted
            resistancePercent = AbilitySystem.ScaleValue(effect.base, effect.scaleMode, effect.perLevel, level), -- Resistance % bonus
        }
    elseif kind == "damageBonus" then
        return {
            type = "damageBonus", -- Effect kind
            scope = effect.scope, -- Damage scope boosted ("all", "firearms", "wands", "bareHand")
            bonusPercent = AbilitySystem.ScaleValue(effect.base, effect.scaleMode, effect.perLevel, level), -- Damage % bonus
        }
    elseif kind == "barrier" then
        return {
            type = "barrier", -- Effect kind
            amount = AbilitySystem.ScaleValue(effect.base, effect.scaleMode, effect.perLevel, level), -- Absorb points
        }
    end

    return nil
end

--- Returns all evaluated effects of an ability at a given level (new tables; empty array when unlearned).
-- @param abilityId string: ability id
-- @param level number: ability level (<= 0 returns an empty array because locked abilities have no effect)
-- @return table: new ordered array of evaluated effect tables
function AbilitySystem.GetEffects(abilityId, level)
    local result = {}
    local def = Abilities[abilityId]
    if not def or level <= 0 then
        return result
    end
    for _, effect in ipairs(def.effects) do
        local evaluated = AbilitySystem.GetEffectValue(effect, level)
        if evaluated then
            result[#result + 1] = evaluated
        end
    end
    return result
end

--- Checks whether an ability can currently be activated by a character.
-- Sustained abilities that are already active can always be toggled off for free.
-- Omitted context fields skip their corresponding check (so callers without combat stats can still validate level).
-- @param sheet table: ability sheet
-- @param abilityId string: ability id to activate
-- @param context table or nil: usage context (fields documented in file header)
-- @return boolean, string or nil: true if activatable, otherwise false plus a reason string
function AbilitySystem.CanUseAbility(sheet, abilityId, context)
    local def = Abilities[abilityId]
    if not def then
        return false, "Unknown ability id: " .. tostring(abilityId)
    end
    if type(sheet) ~= "table" or type(sheet.levels) ~= "table" then
        return false, "Invalid ability sheet"
    end

    local level = sheet.levels[abilityId] or 0
    if level <= 0 then
        return false, "Ability is locked or not part of this character's ability set"
    end

    local ctx = context or {}
    if def.kind == "sustained" and ctx.isSustainedActive then
        return true, nil
    end

    if ctx.energy ~= nil and ctx.energy < def.energyCost then
        return false, "Not enough energy (requires " .. def.energyCost .. ")"
    end
    if ctx.ammo ~= nil and ctx.ammo < def.ammoCost then
        return false, "Not enough ammo (requires " .. def.ammoCost .. ")"
    end

    if ctx.targetDistance ~= nil and def.targetType ~= "self" then
        local minRange, maxRange = AbilitySystem.GetEffectiveRange(abilityId, ctx.weaponMinRange, ctx.weaponMaxRange)
        if ctx.targetDistance < minRange or ctx.targetDistance > maxRange then
            return false, "Target is out of range (" .. minRange .. "-" .. maxRange .. " tiles)"
        end
    end

    return true, nil
end

--- Returns the energy upkeep cost per turn of a sustained ability while it remains active.
-- @param sheet table: ability sheet
-- @param abilityId string: ability id
-- @return number: energy points per turn (0 for non-sustained, unlearned or unknown abilities)
function AbilitySystem.GetSustainedUpkeep(sheet, abilityId)
    local def = Abilities[abilityId]
    if not def or def.kind ~= "sustained" then
        return 0
    end
    local level = AbilitySystem.GetAbilityLevel(sheet, abilityId)
    if level <= 0 then
        return 0
    end
    return def.energyUpkeep
end

--- Evaluates an ability and rolls its misfire chances using a deterministic Rng stream.
-- Effects with failChance == 0 do not consume random numbers. Effects that fail their roll are omitted.
-- @param abilityId string: ability id to execute (caller must have checked CanUseAbility and paid costs)
-- @param level number: current ability level in the sheet
-- @param rng table or nil: Rng stream (sim/Rng.lua); required only when an effect can fail
-- @return table or nil, number or string: array of triggered evaluated effects and failed-effect count,
--         or nil plus error message on invalid arguments
function AbilitySystem.RollEffects(abilityId, level, rng)
    local def = Abilities[abilityId]
    if not def then
        return nil, "Unknown ability id: " .. tostring(abilityId)
    end

    local triggered = {}
    local failedCount = 0
    for index, effect in ipairs(AbilitySystem.GetEffects(abilityId, level)) do
        -- Preserve the fired round's position even if an earlier shot misfired.
        effect.effectIndex = index
        if effect.type == "damage" and effect.failChance > 0 then
            if type(rng) ~= "table" or type(rng.Chance) ~= "function" then
                return nil, "An Rng stream is required to roll abilities with fail chances"
            end
            if rng:Chance(effect.failChance) then
                failedCount = failedCount + 1
            else
                triggered[#triggered + 1] = effect
            end
        else
            triggered[#triggered + 1] = effect
        end
    end
    return triggered, failedCount
end

--- Aggregates the passive bonuses of all learned (level >= 1) passive abilities in a sheet.
-- Iterates sorted ability ids so floating-point summation order is always deterministic.
-- @param sheet table: ability sheet
-- @return table: summary with armorBonuses = { [armorType] = bonusPercent }, resistances = { [damageType] = resistPercent },
--                damageBonuses = { [scope] = bonusPercent } (all values are new tables)
function AbilitySystem.GetPassiveModifiers(sheet)
    local summary = {
        armorBonuses = {},  -- Map armor category -> summed protection % bonus
        resistances = {},   -- Map damageType id -> summed resistance % bonus
        damageBonuses = {}, -- Map scope ("all", "firearms", "wands", "bareHand") -> summed damage % bonus
    }
    if type(sheet) ~= "table" or type(sheet.levels) ~= "table" then
        return summary
    end

    local sortedIds = {}
    for id, level in pairs(sheet.levels) do
        if level > 0 and Abilities[id] then
            sortedIds[#sortedIds + 1] = id
        end
    end
    table.sort(sortedIds)

    for _, id in ipairs(sortedIds) do
        local def = Abilities[id]
        if def.kind == "passive" then
            local level = sheet.levels[id]
            for _, effect in ipairs(def.effects) do
                local evaluated = AbilitySystem.GetEffectValue(effect, level)
                if evaluated then
                    if evaluated.type == "armorBonus" then
                        for _, armorType in ipairs(evaluated.armorTypes) do
                            summary.armorBonuses[armorType] = (summary.armorBonuses[armorType] or 0) + evaluated.bonusPercent
                        end
                    elseif evaluated.type == "resistance" then
                        for _, damageType in ipairs(evaluated.damageTypes) do
                            summary.resistances[damageType] = (summary.resistances[damageType] or 0) + evaluated.resistancePercent
                        end
                    elseif evaluated.type == "damageBonus" then
                        summary.damageBonuses[evaluated.scope] = (summary.damageBonuses[evaluated.scope] or 0) + evaluated.bonusPercent
                    end
                end
            end
        end
    end

    return summary
end

--- Computes the protection multiplier for a worn armor category from learned armor passives.
-- @param sheet table: ability sheet
-- @param armorType string: armor category ("cuirass", "mail", "plate", "clothes", "leather")
-- @return number: multiplier >= 1 (1.0 when no armor passive affects this category)
function AbilitySystem.GetArmorProtectionMultiplier(sheet, armorType)
    local summary = AbilitySystem.GetPassiveModifiers(sheet)
    local bonus = summary.armorBonuses[armorType] or 0
    return 1 + bonus / 100
end

--- Computes the damage multiplier for an attack/ability scope ("firearms", "wands", "bareHand", "all").
-- Combines scope-specific bonuses (e.g. Firearms) with generic "all" bonuses (e.g. Hammer of God).
-- @param sheet table: ability sheet
-- @param scope string or nil: damage scope (nil is treated as "all")
-- @return number: multiplier >= 1 (1.0 when no learned passive boosts this scope)
function AbilitySystem.GetDamageMultiplier(sheet, scope)
    local summary = AbilitySystem.GetPassiveModifiers(sheet)
    local key = scope or "all"
    local bonus = (summary.damageBonuses.all or 0)
    if key ~= "all" then
        bonus = bonus + (summary.damageBonuses[key] or 0)
    end
    return 1 + bonus / 100
end

--- Computes the incoming damage multiplier after passive resistances for a damage type.
-- Resistance is capped at 100% reduction so incoming damage never turns negative.
-- @param sheet table: ability sheet
-- @param damageType string: DamageTypes id (e.g. "Physical", "Fire", "Mental")
-- @return number: multiplier in [0, 1] (1.0 when there is no resistance to that type)
function AbilitySystem.GetResistanceMultiplier(sheet, damageType)
    local summary = AbilitySystem.GetPassiveModifiers(sheet)
    local resist = math.max(0, math.min(100, summary.resistances[damageType] or 0))
    return 1 - resist / 100
end

--- Applies a status effect result to a target's status list (mutates and returns statusList).
-- If the same status is already present, duration refreshes to max(remaining, new) and damagePerTurn to the highest value.
-- @param statusList table: array of status instance tables owned by the caller ({ status, turnsLeft, damagePerTurn })
-- @param statusEffect table: evaluated "status" effect from GetEffects / RollEffects
-- @return table: the same statusList array
function AbilitySystem.ApplyStatus(statusList, statusEffect)
    for _, existing in ipairs(statusList) do
        if existing.status == statusEffect.status then
            existing.turnsLeft = math.max(existing.turnsLeft, statusEffect.duration)
            existing.damagePerTurn = math.max(existing.damagePerTurn or 0, statusEffect.damagePerTurn or 0)
            return statusList
        end
    end
    statusList[#statusList + 1] = {
        status = statusEffect.status, -- Status identifier
        turnsLeft = statusEffect.duration, -- Remaining duration in turns
        damagePerTurn = statusEffect.damagePerTurn or 0, -- HP lost per turn tick
    }
    return statusList
end

--- Applies all "status" effects from a list of evaluated effects to a target's status list.
-- @param statusList table: caller-owned array of status instances
-- @param evaluatedEffects table: array returned by GetEffects or RollEffects
-- @return table: the same statusList array
function AbilitySystem.ApplyStatusEffects(statusList, evaluatedEffects)
    for _, effect in ipairs(evaluatedEffects) do
        if effect.type == "status" then
            AbilitySystem.ApplyStatus(statusList, effect)
        end
    end
    return statusList
end

--- Returns true if a status id is currently active on the target.
-- @param statusList table or nil: array of active status instances
-- @param statusId string: status id to check ("bleeding", "blind", "paralyzed")
-- @return boolean: true when present
function AbilitySystem.HasStatus(statusList, statusId)
    if type(statusList) ~= "table" then
        return false
    end
    for _, entry in ipairs(statusList) do
        if entry.status == statusId and entry.turnsLeft > 0 then
            return true
        end
    end
    return false
end

--- Returns whether a target can perform actions at all ("target can't act" for paralyzed targets).
-- Blind targets can still move and use non-attack abilities; only attacks are forbidden to them (Classes.txt).
-- @param statusList table or nil: array of active status instances
-- @return boolean: false when paralyzed, true otherwise
function AbilitySystem.CanAct(statusList)
    return not AbilitySystem.HasStatus(statusList, "paralyzed")
end

--- Returns whether a target can move to an adjacent tile (paralyzed targets cannot act, so cannot move).
-- @param statusList table or nil: array of active status instances
-- @return boolean: false when paralyzed, true otherwise
function AbilitySystem.CanMove(statusList)
    return not AbilitySystem.HasStatus(statusList, "paralyzed")
end

--- Returns whether a target can perform attacks ("Blind targets can't attack"; paralyzed targets cannot act).
-- @param statusList table or nil: array of active status instances
-- @return boolean: false when blind or paralyzed, true otherwise
function AbilitySystem.CanAttack(statusList)
    return not AbilitySystem.HasStatus(statusList, "paralyzed")
        and not AbilitySystem.HasStatus(statusList, "blind")
end

--- Advances all statuses by one turn, applying periodic HP loss and expiring finished statuses.
-- Pure function: does not mutate statusList; builds fresh status instance tables for the survivors.
-- @param statusList table or nil: array of active status instances
-- @return table, number: new array of remaining status instances (turnsLeft > 0) and total HP lost this turn
function AbilitySystem.AdvanceStatuses(statusList)
    local remaining = {}
    local hpLoss = 0
    if type(statusList) ~= "table" then
        return remaining, 0
    end
    for _, entry in ipairs(statusList) do
        hpLoss = hpLoss + (entry.damagePerTurn or 0)
        local turnsLeft = entry.turnsLeft - 1
        if turnsLeft > 0 then
            remaining[#remaining + 1] = {
                status = entry.status, -- Status identifier
                turnsLeft = turnsLeft, -- Decremented remaining turns
                damagePerTurn = entry.damagePerTurn or 0, -- HP loss per turn tick
            }
        end
    end
    return remaining, hpLoss
end

return AbilitySystem
