-- Pure item generation, equipment, bonuses and consumable rules (Docs/Item system.txt).
-- Pure module: no O3DE APIs, no globals, no module-level mutable state, no math.random.
-- All randomness comes from caller-supplied sim/Rng.lua streams (deterministic).
--
-- Generated item instance shape:
--   definitionId  : base or unique definition id from data/Items.lua
--   id/name/type  : copied from the definition (id stays the definition id)
--   icon          : UI icon asset path, or an empty string when unassigned
--   tier          : "low", "mid", "high" or "ultra"
--   rarity        : "common", "uncommon", "rare", "exceptional" or "mythic"
--   weight, price : item weight and value (rarity scales generated prices)
--   stackable, maxStack, count (optional), effect (consumables), ammoType (ammo)
--   weapon        : deep copy of the weapon profile (weapons)
--   protections   : damageType -> protection % (armor)
--   requirements  : equip restrictions (class/level/attributes)
--   bonuses       : array of bonus tables; count matches rarity (0/1/2/3/4)
--   instanceId    : optional caller-provided unique identifier
--
-- Character equipment fields used by this module (initialized by CharacterStats):
--   inventory     : Inventory table (sim/Inventory.lua)
--   equipment     : map slot -> item instance (slots from Items.Slots)
--   defaultWeapon : weapon profile used when no weapon item is equipped
--   weapon        : current effective weapon profile built from equipment + bonuses

local Items = require("Assets.Scripts.data.Items")
local DamageTypes = require("Assets.Scripts.data.DamageTypes")
local AbilitySystem = require("Assets.Scripts.sim.AbilitySystem")
local DerivedStats = require("Assets.Scripts.sim.DerivedStats")
local Inventory = require("Assets.Scripts.sim.Inventory")
local Rng = require("Assets.Scripts.sim.Rng")

local ItemSystem = {}

ItemSystem.ABILITY_KEYS = { "strength", "dexterity", "intelligence", "constitution" }

--- Deep-copies plain Lua tables (definitions contain only primitive values and nested tables).
-- @param value any: value to copy
-- @return any: independent copy
local function deepCopy(value)
    if type(value) ~= "table" then
        return value
    end
    local copy = {}
    for key, item in pairs(value) do
        copy[key] = deepCopy(item)
    end
    return copy
end

--- Returns true when value is a non-empty string.
-- @param value any: value to test
-- @return boolean: true for non-empty strings
local function isNonEmptyString(value)
    return type(value) == "string" and value ~= ""
end

--- returns true when value is a number in [1, #list] (integer index into an array).
-- @param list table: array to test against
-- @param index any: candidate index
-- @return boolean: true when index is an integer in range
local function isValidIndex(list, index)
    return type(index) == "number" and index >= 1 and index <= #list and index % 1 == 0
end

--- Returns a fresh ordered array of sorted map keys for deterministic iteration.
-- @param map table or nil: key map
-- @return table: sorted array of keys
local function sortedKeys(map)
    local keys = {}
    for key in pairs(map or {}) do
        keys[#keys + 1] = key
    end
    table.sort(keys, function(a, b)
        return tostring(a) < tostring(b)
    end)
    return keys
end

--- Weighted deterministic pick from an ordered id array.
-- @param ids table: ordered array of ids
-- @param weights table: parallel array of positive weights (or map id -> weight)
-- @param rng table or nil: Rng stream; nil picks the first id
-- @return string or nil: selected id
local function weightedPick(ids, weights, rng)
    if type(ids) ~= "table" or #ids == 0 then
        return nil
    end
    if type(rng) ~= "table" or type(rng.Int) ~= "function" then
        return ids[1]
    end
    local total = 0.0
    local resolved = {}
    for index, id in ipairs(ids) do
        local weight = 1
        if type(weights) == "table" then
            weight = weights[id]
            if weight == nil then
                weight = weights[index]
            end
        end
        if type(weight) ~= "number" or weight <= 0 then
            weight = 0
        end
        resolved[index] = weight
        total = total + weight
    end
    if total <= 0 then
        return ids[1]
    end
    -- Generate an integer in thousandths to stay compatible with integer Rng:Int.
    local roll = rng:Int(1, math.max(1, math.floor(total * 1000 + 0.5)))
    local cursor = 0.0
    for index, id in ipairs(ids) do
        cursor = cursor + resolved[index] * 1000
        if roll <= cursor then
            return id
        end
    end
    return ids[#ids]
end

--- Resolves a definition from a string id or item instance.
-- @param itemOrId string or table: definition id or item instance
-- @return table or nil: read-only definition from data/Items.lua
function ItemSystem.GetDefinition(itemOrId)
    local id = itemOrId
    if type(itemOrId) == "table" then
        id = itemOrId.definitionId or itemOrId.id
    end
    if not isNonEmptyString(id) then
        return nil
    end
    return Items.Definitions[id]
end

--- Validates a tier id.
-- @param tier any: candidate tier id
-- @return boolean: true when tier exists in Items.TierInfo
function ItemSystem.IsValidTier(tier)
    return type(tier) == "string" and Items.TierInfo[tier] ~= nil
end

--- Validates a rarity id.
-- @param rarity any: candidate rarity id
-- @return boolean: true when rarity exists in Items.RarityInfo
function ItemSystem.IsValidRarity(rarity)
    return type(rarity) == "string" and Items.RarityInfo[rarity] ~= nil
end

--- Returns the zero-based index of a tier (low=0, mid=1, high=2, ultra=3).
-- @param tier string: tier id
-- @return number: tier index (0 for unknown/low)
function ItemSystem.GetTierIndex(tier)
    for index, id in ipairs(Items.Tiers) do
        if id == tier then
            return index - 1
        end
    end
    return 0
end

--- Returns the highest tier unlocked by a player level (the tier corresponding to that level).
-- @param level number: player character level (>= 1)
-- @return string: tier id ("low", "mid", "high" or "ultra")
function ItemSystem.GetTierForLevel(level)
    local currentLevel = math.max(1, math.floor(level or 1))
    local result = Items.Tiers[1]
    for _, tierId in ipairs(Items.Tiers) do
        local info = Items.TierInfo[tierId]
        if info and currentLevel >= info.minLevel then
            result = tierId
        end
    end
    return result
end

--- Returns all tiers unlocked at a player level in ascending order.
-- @param level number: player character level
-- @return table: ordered array of tier ids
function ItemSystem.GetUnlockedTiers(level)
    local currentLevel = math.max(1, math.floor(level or 1))
    local result = {}
    for _, tierId in ipairs(Items.Tiers) do
        local info = Items.TierInfo[tierId]
        if info and currentLevel >= info.minLevel then
            result[#result + 1] = tierId
        end
    end
    if #result == 0 then
        result[1] = Items.Tiers[1]
    end
    return result
end

--- Rolls a drop tier using weights among the tiers unlocked at playerLevel.
-- Higher player levels unlock more/higher tiers, so they appear more often in drops.
-- @param level number: player level
-- @param rng table or nil: Rng stream (nil returns the highest unlocked tier)
-- @return string: chosen tier id
function ItemSystem.SelectTier(level, rng)
    local unlocked = ItemSystem.GetUnlockedTiers(level)
    if type(rng) ~= "table" or type(rng.Int) ~= "function" then
        return unlocked[#unlocked]
    end
    local weights = {}
    for index, tierId in ipairs(unlocked) do
        local info = Items.TierInfo[tierId]
        local weight = info.dropWeight or 1
        -- Each unlocked tier reduces the relative frequency of obsolete equipment.
        weights[tierId] = weight / (4 ^ (#unlocked - index))
    end
    return weightedPick(unlocked, weights, rng) or unlocked[#unlocked]
end

--- Rolls an item rarity using RarityInfo weights (higher tiers slightly favor rarer items).
-- @param tier string or nil: item tier id
-- @param rng table or nil: Rng stream (nil returns "common")
-- @return string: chosen rarity id
function ItemSystem.SelectRarity(tier, rng)
    if type(rng) ~= "table" or type(rng.Int) ~= "function" then
        return "common"
    end
    local tierIndex = ItemSystem.GetTierIndex(tier)
    local weights = {}
    for _, rarityId in ipairs(Items.Rarities) do
        local info = Items.RarityInfo[rarityId]
        local weight = info.dropWeight or 1
        if rarityId ~= "common" then
            weight = weight * (1 + tierIndex * 0.35)
        end
        weights[rarityId] = weight
    end
    return weightedPick(Items.Rarities, weights, rng) or "common"
end

--- Evaluates one BonusPool entry into a concrete bonus table for a tier.
-- @param entry table: pool entry from Items.BonusPool
-- @param tierIndex number: zero-based tier index
-- @param rng table or nil: Rng stream for pickAbility/pickDamageType choices
-- @return table: new bonus table
function ItemSystem.RollBonus(entry, tierIndex, rng)
    local index = math.max(0, math.floor(tierIndex or 0))
    local kind = entry.kind
    if kind == "attribute" then
        return {
            kind = "attribute",
            attribute = entry.attribute,
            value = math.floor((entry.base or 0) + (entry.perTier or 0) * index + 0.5),
        }
    elseif kind == "skill" then
        local abilityId = entry.abilityId
        if not abilityId and entry.pickAbility then
            local available = Items.AbilityIds
            if type(rng) == "table" and type(rng.Int) == "function" then
                abilityId = available[rng:Int(1, #available)]
            else
                abilityId = available[1]
            end
        end
        return {
            kind = "skill",
            abilityId = abilityId,
            levels = math.max(1, math.floor((entry.base or 1) + (entry.perTier or 0) * index + 0.5)),
        }
    elseif kind == "extraDamageType" then
        local damageType = entry.damageType
        if not damageType and entry.pickDamageType then
            local available = Items.BonusDamageTypes
            if type(rng) == "table" and type(rng.Int) == "function" then
                damageType = available[rng:Int(1, #available)]
            else
                damageType = available[1]
            end
        end
        return {
            kind = "extraDamageType",
            damageType = damageType,
            amount = math.max(1, math.floor((entry.base or 1) + (entry.perTier or 0) * index + 0.5)),
        }
    elseif kind == "protection" then
        return {
            kind = "protection",
            damageType = entry.damageType,
            value = (entry.base or 0) + (entry.perTier or 0) * index,
        }
    elseif kind == "resistance" then
        return {
            kind = "resistance",
            damageType = entry.damageType,
            value = (entry.base or 0) + (entry.perTier or 0) * index,
        }
    elseif kind == "stat" then
        return {
            kind = "stat",
            stat = entry.stat,
            value = (entry.base or 0) + (entry.perTier or 0) * index,
        }
    elseif kind == "damageBonus" then
        return {
            kind = "damageBonus",
            scope = entry.scope,
            value = (entry.base or 0) + (entry.perTier or 0) * index,
        }
    elseif kind == "onHitStatus" then
        return {
            kind = "onHitStatus",
            status = entry.status,
            turns = math.max(1, math.floor((entry.base or 1) + (entry.perTier or 0) * index + 0.5)),
            damagePerTurn = (entry.damageBase or 0) + (entry.damagePerTier or 0) * index,
        }
    end
    return nil
end

--- Generates `count` distinct random bonuses for a tier.
-- @param count number: exact number of bonuses to generate (0 for common items)
-- @param tier string: item tier id
-- @param rng table or nil: Rng stream (nil picks the first pool entries)
-- @return table: ordered array of bonus tables of length min(count, #pool)
function ItemSystem.GenerateBonuses(count, tier, rng)
    local bonuses = {}
    local wanted = math.max(0, math.floor(count or 0))
    local pool = Items.BonusPool
    if wanted == 0 or #pool == 0 then
        return bonuses
    end
    local tierIndex = ItemSystem.GetTierIndex(tier)
    local used = {}
    local guard = 0
    while #bonuses < wanted and #bonuses < #pool and guard < #pool * 4 do
        guard = guard + 1
        local poolIndex
        if type(rng) == "table" and type(rng.Int) == "function" then
            poolIndex = rng:Int(1, #pool)
        else
            poolIndex = #bonuses + 1
        end
        if not used[poolIndex] then
            used[poolIndex] = true
            local bonus = ItemSystem.RollBonus(pool[poolIndex], tierIndex, rng)
            if bonus then
                bonuses[#bonuses + 1] = bonus
            end
        end
    end
    -- Deterministic fallback if random picks collided too often.
    if #bonuses < wanted then
        for poolIndex, entry in ipairs(pool) do
            if #bonuses >= wanted then
                break
            end
            if not used[poolIndex] then
                used[poolIndex] = true
                local bonus = ItemSystem.RollBonus(entry, tierIndex, rng)
                if bonus then
                    bonuses[#bonuses + 1] = bonus
                end
            end
        end
    end
    return bonuses
end

--- Roll bonuses that apply to the way the item is actually used.
-- @param definition table: immutable item template
-- @param rarity string: selected rarity
-- @param tier string: selected tier
-- @param rng table or nil: loot stream
-- @return table: ordered list of bonuses
local function rollItemBonuses(definition, rarity, tier, rng)
    local count = Items.RarityInfo[rarity].bonusCount
    if not definition.stackable then
        return ItemSystem.GenerateBonuses(count, tier, rng)
    end
    local bonuses = {}
    local scale = 1 + ItemSystem.GetTierIndex(tier)
    local types = deepCopy(Items.BonusDamageTypes)
    for index = 1, count do
        if definition.effect and not definition.effect.thrown then
            -- Potions can restore both resources in addition to their base effect.
            local resource = rng and rng:Int(1, 2) or 1
            bonuses[index] = { kind = "restore", resource = resource == 1 and "hp" or "energy",
                amount = scale * (rng and rng:Int(2, 5) or 2) }
        else
            local damageType = table.remove(types, rng and rng:Int(1, #types) or 1)
            bonuses[index] = { kind = "extraDamageType", damageType = damageType, amount = scale * 2 }
        end
    end
    return bonuses
end

--- Copies a definition into a fresh mutable item instance.
-- @param definition table: definition from Items.Definitions
-- @param opts table or nil: { tier, rarity, bonuses, price, uid, scalePrice }
-- @return table: fresh item instance
function ItemSystem.InstantiateDefinition(definition, opts)
    local options = opts or {}
    local rarity = options.rarity or definition.rarity or "common"
    if not ItemSystem.IsValidRarity(rarity) then
        rarity = "common"
    end
    local item = deepCopy(definition)
    item.definitionId = definition.id
    item.id = definition.id
    item.tier = options.tier or definition.tier
    item.rarity = rarity
    item.unique = definition.unique == true
    item.bonuses = options.bonuses or deepCopy(definition.bonuses or {})
    item.count = nil
    if options.uid ~= nil then
        item.instanceId = options.uid
    end
    if type(options.price) == "number" then
        item.price = options.price
    elseif options.scalePrice == true then
        local mult = Items.RarityInfo[rarity] and Items.RarityInfo[rarity].priceMultiplier or 1
        item.price = math.floor((definition.price or 0) * mult + 0.5)
    end
    return item
end

--- Creates a starting or NPC weapon item from a raw weapon profile.
-- @param profile table: weapon profile (icon, family, minRange, maxRange, damage, damageType, ...)
-- @param opts table or nil: { id, name, tier, rarity, weight, price }
-- @return table: fresh weapon item instance
function ItemSystem.CreateFromWeaponProfile(profile, opts)
    local options = opts or {}
    local weapon = deepCopy(profile or {})
    if type(weapon.damageTypes) ~= "table" then
        local amount = weapon.damage or 1
        weapon.damageTypes = { { damageType = weapon.damageType or "Physical", amount = amount } }
    end
    return {
        definitionId = options.id or "custom_weapon",
        id = options.id or "custom_weapon",
        name = options.name or "Weapon",
        icon = weapon.icon or "",
        type = "weapon",
        tier = options.tier or "low",
        rarity = options.rarity or "common",
        weight = options.weight or 1.0,
        price = options.price or 0,
        stackable = false,
        count = 1,
        unique = false,
        bonuses = deepCopy(options.bonuses or {}),
        weapon = weapon,
    }
end

--- Generates an item deterministically from options or from a seeded Rng stream.
-- opts fields:
--   rng          : Rng stream (optional; seed is used when rng is omitted)
--   seed         : numeric seed for a fresh Rng stream
--   playerLevel  : player level used to roll tier and rarity (alias: level)
--   tier         : explicit tier id ("low", "mid", "high", "ultra")
--   rarity       : explicit rarity id ("common", "uncommon", "rare", "exceptional", "mythic")
--   type         : optional item type filter for random base selection
--   itemId/id    : definition id (base or unique); bypasses random selection
--   uid          : optional instance id copied into item.instanceId
-- @param opts table or nil: generation options
-- @return table or nil, string or nil: generated item, or nil plus error message
function ItemSystem.GenerateItem(opts)
    local options = opts or {}
    local level = math.max(1, math.floor(options.playerLevel or options.level or 1))
    local rng = options.rng
    if rng == nil and options.seed ~= nil then
        rng = Rng.New(options.seed)
    end

    local explicitId = options.itemId or options.id or options.definitionId
    if explicitId ~= nil then
        local definition = Items.Definitions[explicitId]
        if definition == nil then
            return nil, "Unknown item definition id: " .. tostring(explicitId)
        end
        local rarity = options.rarity or definition.rarity or "common"
        if not ItemSystem.IsValidRarity(rarity) then
            rarity = "common"
        end
        local bonuses = deepCopy(definition.bonuses or {})
        if definition.unique then
            rarity = definition.rarity
        elseif options.rarity then
            bonuses = rollItemBonuses(definition, rarity, options.tier or definition.tier, rng)
        end
        return ItemSystem.InstantiateDefinition(definition, {
            tier = options.tier or definition.tier,
            rarity = rarity,
            bonuses = bonuses,
            uid = options.uid,
            scalePrice = false,
        }), nil
    end

    local tier = options.tier
    if tier ~= nil and not ItemSystem.IsValidTier(tier) then
        return nil, "Unknown item tier: " .. tostring(tier)
    end
    if tier == nil then
        tier = ItemSystem.SelectTier(level, rng)
    end

    local rarity = options.rarity
    if rarity ~= nil and not ItemSystem.IsValidRarity(rarity) then
        return nil, "Unknown item rarity: " .. tostring(rarity)
    end
    if rarity == nil then
        rarity = ItemSystem.SelectRarity(tier, rng)
    end

    local requestedType = options.type
    if requestedType ~= nil then
        local validType = false
        for _, typeId in ipairs(Items.Types) do
            if typeId == requestedType then
                validType = true
                break
            end
        end
        if not validType then
            return nil, "Unknown item type: " .. tostring(requestedType)
        end
    end

    -- Prefer templates matching the rolled/requested tier and type; relax constraints if needed.
    local candidates = {}
    for _, id in ipairs(Items.BaseItems) do
        local definition = Items.Definitions[id]
        if (requestedType == nil or definition.type == requestedType) and definition.tier == tier then
            candidates[#candidates + 1] = definition
        end
    end
    if #candidates == 0 then
        for _, id in ipairs(Items.BaseItems) do
            local definition = Items.Definitions[id]
            if requestedType == nil or definition.type == requestedType then
                candidates[#candidates + 1] = definition
            end
        end
    end
    if #candidates == 0 then
        return nil, "No item template available for type: " .. tostring(requestedType)
    end

    local definition
    if type(rng) == "table" and type(rng.Int) == "function" then
        definition = candidates[rng:Int(1, #candidates)]
    else
        definition = candidates[1]
    end

    local bonuses = rollItemBonuses(definition, rarity, tier, rng)
    local item = ItemSystem.InstantiateDefinition(definition, {
        tier = tier,
        rarity = rarity,
        bonuses = bonuses,
        uid = options.uid,
        scalePrice = true,
    })
    item.rolled = true
    return item, nil
end

--- Rolls one drop item for a player level (convenience wrapper around GenerateItem).
-- @param rng table: Rng stream
-- @param opts table or nil: { playerLevel/level, tier, rarity, type, dropChance }
-- @return table or nil: generated item, or nil when the drop chance failed
function ItemSystem.RollLoot(rng, opts)
    local options = opts or {}
    local chance = options.dropChance
    if type(chance) == "number" and chance < 1 then
        if type(rng) ~= "table" or type(rng.Chance) ~= "function" or not rng:Chance(chance) then
            return nil
        end
    end
    local item = ItemSystem.GenerateItem({
        rng = rng,
        playerLevel = options.playerLevel or options.level or 1,
        tier = options.tier,
        rarity = options.rarity,
        type = options.type,
        uid = options.uid,
    })
    return item
end

--- Rolls an array of loot drops (deterministic in stream order).
-- @param rng table: Rng stream
-- @param opts table or nil: { playerLevel/level, count, dropChance, type }
-- @return table: ordered array of generated items
function ItemSystem.GenerateLoot(rng, opts)
    local options = opts or {}
    local count = math.max(0, math.floor(options.count or 1))
    local drops = {}
    for _ = 1, count do
        local item = ItemSystem.RollLoot(rng, options)
        if item ~= nil then
            drops[#drops + 1] = item
        end
    end
    return drops
end

--- Effective attribute value used for equip requirements (base + temporary + equipped items).
-- @param char table: character table
-- @param attributeKey string: lowercase attribute key
-- @return number: effective attribute value (>= 1)
function ItemSystem.GetEffectiveAttribute(char, attributeKey)
    local base = (char and char.baseAttributes and char.baseAttributes[attributeKey]) or 1
    local modifier = (char and char.attributeModifiers and char.attributeModifiers[attributeKey]) or 0
    local equipment = ItemSystem.GetEquipmentModifiers(char)
    local bonus = equipment.attributes[attributeKey] or 0
    return math.max(1, math.floor(base + modifier + bonus))
end

--- Checks all equip requirements of an item against a character.
-- Supports classId/classIds, minLevel and attributes (>= requirement).
-- @param item table: item instance
-- @param char table: character attempting to equip
-- @return boolean, string or nil: true when allowed, otherwise false plus reason
function ItemSystem.CheckRequirements(item, char)
    if type(item) ~= "table" then
        return false, "Invalid item"
    end
    if type(char) ~= "table" then
        return false, "Invalid character"
    end
    local requirements = item.requirements
    if type(requirements) ~= "table" then
        return true, nil
    end

    local requiredClass = requirements.classId
    if requiredClass ~= nil and char.classId ~= requiredClass then
        return false, "Requires class " .. tostring(requiredClass)
    end
    if type(requirements.classIds) == "table" then
        local matched = false
        for _, classId in ipairs(requirements.classIds) do
            if char.classId == classId then
                matched = true
                break
            end
        end
        if not matched then
            return false, "Class requirement not met"
        end
    end

    if type(requirements.minLevel) == "number" then
        local level = (char.sheet and char.sheet.level) or 1
        if level < requirements.minLevel then
            return false, "Requires character level " .. tostring(requirements.minLevel)
        end
    end

    if type(requirements.attributes) == "table" then
        local keys = sortedKeys(requirements.attributes)
        for _, attributeKey in ipairs(keys) do
            local required = requirements.attributes[attributeKey]
            local actual = ItemSystem.GetEffectiveAttribute(char, attributeKey)
            if actual < required then
                return false, "Requires " .. tostring(attributeKey) .. " >= " .. tostring(required)
            end
        end
    end
    return true, nil
end

--- Returns the canonical equipment slot an item occupies (nil for non-equippable items).
-- @param item table: item instance
-- @param requestedSlot string or nil: explicit destination slot (for rings: ring1/ring2)
-- @param equipment table or nil: current equipment used to auto-pick a free ring slot
-- @return string or nil: slot id from Items.Slots, or nil when not equippable
function ItemSystem.GetSlotForItem(item, requestedSlot, equipment)
    if type(item) ~= "table" then
        return nil
    end
    if item.type == "weapon" then
        return "weapon"
    elseif item.type == "amulet" then
        return "amulet"
    elseif item.type == "armor" then
        local slot = requestedSlot or item.slot or "body"
        if slot == "head" or slot == "body" or slot == "hands" or slot == "feet" or slot == "back" then
            return slot
        end
        return nil
    elseif item.type == "ring" then
        if requestedSlot == "ring1" or requestedSlot == "ring2" or requestedSlot == "ring" then
            if requestedSlot == "ring1" or requestedSlot == "ring2" then
                return requestedSlot
            end
            requestedSlot = nil
        end
        if requestedSlot ~= nil then
            return nil
        end
        local equipped = equipment or {}
        if equipped.ring1 == nil then
            return "ring1"
        elseif equipped.ring2 == nil then
            return "ring2"
        end
        return "ring1"
    end
    return nil
end

--- Returns whether a character can equip an item (type, slot, requirements, NPC rule).
-- @param char table: character
-- @param item table: item instance
-- @param slot string or nil: optional explicit slot
-- @return boolean, string or nil, string or nil: ok, reason, resolved slot
function ItemSystem.CanEquipItem(char, item, slot)
    if type(char) ~= "table" or type(item) ~= "table" then
        return false, "Invalid character or item", nil
    end
    if item.type ~= "weapon" and item.type ~= "armor" and item.type ~= "ring" and item.type ~= "amulet" then
        return false, "Item cannot be equipped", nil
    end
    if char.isPlayer == false and item.type ~= "weapon" then
        return false, "NPCs can only equip a weapon", nil
    end
    local resolvedSlot = ItemSystem.GetSlotForItem(item, slot, char.equipment)
    if resolvedSlot == nil or (item.type == "armor" and resolvedSlot ~= (item.slot or "body"))
        or (slot and slot ~= resolvedSlot and not (item.type == "ring" and slot == "ring")) then
        return false, "Invalid equipment slot", nil
    end
    local ok, reason = ItemSystem.CheckRequirements(item, char)
    if not ok then
        return false, reason, resolvedSlot
    end
    return true, nil, resolvedSlot
end

--- Checks whether a consumable item can be used by a character right now.
-- @param char table: character
-- @param item table: consumable item instance
-- @return boolean, string or nil: true when usable, otherwise false plus reason
function ItemSystem.CanUseItem(char, item)
    if type(char) ~= "table" or type(item) ~= "table" then
        return false, "Invalid character or item"
    end
    if item.type ~= "consumable" and item.type ~= "ammo" then
        return false, "Item is not usable"
    end
    if type(item.effect) ~= "table" then
        return false, "Item has no use effect"
    end
    if char.alive == false then
        return false, "Character is dead"
    end
    local effectType = item.effect.type
    if effectType == "heal" or effectType == "energy" or effectType == "cure" then
        return true, nil
    end
    if effectType == "damage" then
        if item.effect.thrown == true then
            return true, nil
        end
        return false, "Item effect requires a target"
    end
    return false, "Unknown item effect: " .. tostring(effectType)
end

--- Aggregates all equipment and bonus modifiers of a character into fresh tables.
-- Deterministic slot and bonus iteration order; never mutates character or item definitions.
-- @param char table or nil: character table with optional equipment map
-- @return table: summary {
--   attributes, stats, protections, resistances, totalResistances, damageBonuses,
--   abilityLevels, extraDamageTypes (map), extraDamageList (ordered array),
--   onHitStatuses (ordered array) }
function ItemSystem.GetEquipmentModifiers(char)
    local summary = {
        attributes = { strength = 0, dexterity = 0, intelligence = 0, constitution = 0 },
        stats = {
            maxHp = 0, maxEnergy = 0, hpRegen = 0, energyRegen = 0,
            evasionChance = 0, meleeBonus = 0, spellBonus = 0, castBonusPercent = 0,
        },
        protections = {},
        resistances = {},
        totalResistances = {},
        damageBonuses = {},
        abilityLevels = {},
        extraDamageTypes = {},
        extraDamageList = {},
        onHitStatuses = {},
    }
    if type(char) ~= "table" or type(char.equipment) ~= "table" then
        return summary
    end

    local effectiveSheet = ItemSystem.GetEffectiveSheet(char)
    for _, slot in ipairs(Items.Slots) do
        local item = char.equipment[slot]
        if type(item) == "table" then
            -- Armor base protections are scaled by the armor-category abilities (Light/Heavy armor).
            if item.type == "armor" and type(item.protections) == "table" then
                local armorType = item.armorType or "clothes"
                local multiplier = AbilitySystem.GetArmorProtectionMultiplier(effectiveSheet, armorType)
                for _, damageType in ipairs(sortedKeys(item.protections)) do
                    local value = item.protections[damageType]
                    if type(value) == "number" then
                        summary.protections[damageType] =
                            (summary.protections[damageType] or 0) + value * multiplier
                    end
                end
            end

            for _, bonus in ipairs(item.bonuses or {}) do
                local kind = bonus.kind
                if kind == "attribute" then
                    local key = bonus.attribute
                    if summary.attributes[key] ~= nil then
                        summary.attributes[key] = summary.attributes[key] + (bonus.value or 0)
                    end
                elseif kind == "skill" then
                    if isNonEmptyString(bonus.abilityId) then
                        summary.abilityLevels[bonus.abilityId] =
                            (summary.abilityLevels[bonus.abilityId] or 0) + (bonus.levels or 0)
                    end
                elseif kind == "extraDamageType" then
                    local damageType = bonus.damageType
                    local value = bonus.amount or 0
                    if isNonEmptyString(damageType) and value ~= 0 then
                        summary.extraDamageTypes[damageType] =
                            (summary.extraDamageTypes[damageType] or 0) + value
                        summary.extraDamageList[#summary.extraDamageList + 1] = {
                            damageType = damageType,
                            amount = value,
                        }
                    end
                elseif kind == "protection" then
                    if isNonEmptyString(bonus.damageType) then
                        summary.protections[bonus.damageType] =
                            (summary.protections[bonus.damageType] or 0) + (bonus.value or 0)
                    end
                elseif kind == "resistance" then
                    if isNonEmptyString(bonus.damageType) then
                        summary.resistances[bonus.damageType] =
                            (summary.resistances[bonus.damageType] or 0) + (bonus.value or 0)
                    end
                elseif kind == "stat" then
                    if summary.stats[bonus.stat] ~= nil then
                        summary.stats[bonus.stat] = summary.stats[bonus.stat] + (bonus.value or 0)
                    end
                elseif kind == "damageBonus" then
                    local scope = bonus.scope or "all"
                    summary.damageBonuses[scope] =
                        (summary.damageBonuses[scope] or 0) + (bonus.value or 0)
                elseif kind == "onHitStatus" then
                    summary.onHitStatuses[#summary.onHitStatuses + 1] = {
                        status = bonus.status,
                        turns = bonus.turns or 1,
                        damagePerTurn = bonus.damagePerTurn or 0,
                    }
                end
            end
        end
    end

    for _, damageType in ipairs(sortedKeys(summary.protections)) do
        summary.totalResistances[damageType] = (summary.totalResistances[damageType] or 0)
            + summary.protections[damageType]
    end
    for _, damageType in ipairs(sortedKeys(summary.resistances)) do
        summary.totalResistances[damageType] = (summary.totalResistances[damageType] or 0)
            + summary.resistances[damageType]
    end

    return summary
end

--- Returns the item resistance/protection percentage for one damage type.
-- @param char table or nil: character table
-- @param damageType string: DamageTypes id
-- @return number: resistance percentage contributed by equipment
function ItemSystem.GetItemResistancePercent(char, damageType)
    local summary = ItemSystem.GetEquipmentModifiers(char)
    return summary.totalResistances[damageType] or 0
end

--- Returns the extra damage multiplier contributed by equipment damage bonuses.
-- Combines "all" scope bonuses with scope-specific bonuses (multiplicative with abilities).
-- @param char table or nil: character table
-- @param scope string or nil: damage scope ("all", "firearms", "wands", "bareHand")
-- @return number: multiplier >= 0 (1 + combined bonus / 100)
function ItemSystem.GetEquipmentDamageMultiplier(char, scope)
    local summary = ItemSystem.GetEquipmentModifiers(char)
    local key = scope or "all"
    local bonus = summary.damageBonuses.all or 0
    if key ~= "all" then
        bonus = bonus + (summary.damageBonuses[key] or 0)
    end
    return 1 + bonus / 100
end

--- Build a combat-only view without modifying learned levels or upgrade costs.
-- @param char table: character whose equipped skill bonuses apply
-- @return table: effective ability sheet, or the original when no bonuses apply
function ItemSystem.GetEffectiveSheet(char)
    local sheet = char.sheet
    if not sheet or not sheet.levels then
        return sheet
    end
    local result = sheet
    for _, slot in ipairs(Items.Slots) do
        local item = char.equipment and char.equipment[slot]
        for _, bonus in ipairs(item and item.bonuses or {}) do
            local id = bonus.abilityId
            if bonus.kind == "skill" and sheet.levels[id] ~= nil then
                if result == sheet then
                    result = { levels = deepCopy(sheet.levels), level = sheet.level }
                end
                result.levels[id] = result.levels[id] + (bonus.levels or 0)
            end
        end
    end
    return result
end

--- Returns the ability level bonus granted by equipped items for one ability.
-- @param char table or nil: character table
-- @param abilityId string: ability id from data/Abilities.lua
-- @return number: extra levels >= 0
function ItemSystem.GetAbilityLevelBonus(char, abilityId)
    local summary = ItemSystem.GetEquipmentModifiers(char)
    return summary.abilityLevels[abilityId] or 0
end

--- Returns a fresh map of all ability level bonuses granted by equipment.
-- @param char table or nil: character table
-- @return table: { [abilityId] = bonusLevels }
function ItemSystem.GetAbilityLevelBonuses(char)
    return deepCopy(ItemSystem.GetEquipmentModifiers(char).abilityLevels)
end

--- Effective ability level including item "skill" bonuses.
-- Bonuses only apply to abilities present in the character's sheet (locked class abilities can be
-- brought above 0 by an item skill bonus).
-- @param char table: character table
-- @param abilityId string: ability id
-- @return number: effective ability level (>= 0)
function ItemSystem.GetEffectiveAbilityLevel(char, abilityId)
    if type(char) ~= "table" then
        return 0
    end
    local level = AbilitySystem.GetAbilityLevel(ItemSystem.GetEffectiveSheet(char), abilityId)
    return level
end

--- Builds the current effective weapon profile from the equipped weapon item + bonuses.
-- If no weapon item is equipped, copies char.defaultWeapon (or an empty profile).
-- Extra damage type bonuses are merged into weapon.damageTypes in deterministic order.
-- @param char table: character table
-- @return table: fresh weapon profile table
function ItemSystem.GetWeaponProfile(char)
    local weapon = nil
    local equipped = char and char.equipment and char.equipment.weapon
    if type(equipped) == "table" and type(equipped.weapon) == "table" then
        weapon = deepCopy(equipped.weapon)
    else
        weapon = deepCopy(char and char.defaultWeapon or char and char.weapon or {})
    end

    if type(weapon.damageTypes) ~= "table" then
        weapon.damageTypes = {
            { damageType = weapon.damageType or "Physical", amount = weapon.damage or 1 },
        }
    end

    local summary = ItemSystem.GetEquipmentModifiers(char)
    local baseDamage = 0
    for index, component in ipairs(weapon.damageTypes) do
        local entry = { damageType = component.damageType or "Physical", amount = component.amount or 0 }
        weapon.damageTypes[index] = entry
        baseDamage = baseDamage + entry.amount
    end
    -- Apply extra damage type bonuses once per damage type in deterministic order.
    local applied = {}
    for _, extra in ipairs(summary.extraDamageList) do
        local key = tostring(extra.damageType)
        -- Merge repeated extra entries for the same type only once per item summary total.
        if not applied[key] then
            local total = summary.extraDamageTypes[extra.damageType] or 0
            applied[key] = true
            local found = false
            for _, component in ipairs(weapon.damageTypes) do
                if component.damageType == extra.damageType then
                    component.amount = component.amount + total
                    found = true
                    break
                end
            end
            if not found then
                weapon.damageTypes[#weapon.damageTypes + 1] = {
                    damageType = extra.damageType,
                    amount = total,
                }
            end
        end
    end
    local totalDamage = 0
    for _, component in ipairs(weapon.damageTypes) do
        totalDamage = totalDamage + (component.amount or 0)
    end
    if totalDamage > 0 then
        weapon.damage = totalDamage
    elseif weapon.damage == nil then
        weapon.damage = baseDamage
    end
    if weapon.damageType == nil and #weapon.damageTypes > 0 then
        weapon.damageType = weapon.damageTypes[1].damageType
    end
    return weapon
end

--- Returns the list of on-hit status effects granted by equipped items (fresh copies).
-- @param char table or nil: character table
-- @return table: ordered array of { status, turns, damagePerTurn }
function ItemSystem.GetOnHitStatuses(char)
    return deepCopy(ItemSystem.GetEquipmentModifiers(char).onHitStatuses)
end

--- Recomputes the character's effective weapon and derived stats after item changes.
-- O3DE also preloads nested requires, so this module must never import CharacterStats.
-- @param char table: character table to refresh
-- @return nil
function ItemSystem.RefreshCharacter(char)
    if type(char) ~= "table" then
        return
    end
    char.weapon = ItemSystem.GetWeaponProfile(char)
    local sheet = ItemSystem.GetEffectiveSheet(char)
    DerivedStats.Recalculate(char, ItemSystem.GetEquipmentModifiers(char), sheet)
    -- Losing the last item-granted level must also remove its active barrier.
    for _, id in ipairs(sortedKeys(char.sustained or {})) do
        if AbilitySystem.GetAbilityLevel(sheet, id) <= 0 then
            DerivedStats.StopSustained(char, id)
        end
    end
end

--- Equips an item from the character's inventory into its slot.
-- Rings auto-select ring1/ring2 when no slot is given. Replaces any item in that slot.
-- @param char table: character table (must own char.inventory)
-- @param itemOrIndex table or number: item instance or inventory array index
-- @param slot string or nil: optional explicit slot (ring1/ring2 for rings; head/body/... for armor)
-- @return boolean, string or nil, string or nil: ok, rejection reason, equipped slot
function ItemSystem.EquipItem(char, itemOrIndex, slot)
    if type(char) ~= "table" then
        return false, "Invalid character", nil
    end
    local item, index = nil, nil
    if type(char.inventory) == "table" then
        item, index = Inventory.ResolveItem(char.inventory, itemOrIndex)
        if item == nil then
            return false, "Item is not in the character inventory", nil
        end
    elseif type(itemOrIndex) == "table" then
        item = itemOrIndex
    else
        return false, "Character has no inventory", nil
    end

    local ok, reason, resolvedSlot = ItemSystem.CanEquipItem(char, item, slot)
    if not ok then
        return false, reason, nil
    end

    if type(char.equipment) ~= "table" then
        char.equipment = {}
    end
    -- An item can occupy only one slot at a time.
    for otherSlot, otherItem in pairs(char.equipment) do
        if otherItem == item then
            char.equipment[otherSlot] = nil
        end
    end
    char.equipment[resolvedSlot] = item
    ItemSystem.RefreshCharacter(char)
    return true, nil, resolvedSlot
end

--- Clears one equipment slot and recalculates character stats.
-- @param char table: character table
-- @param slot string: slot id from Items.Slots
-- @return boolean, table or nil: true when an item was removed, plus the removed item
function ItemSystem.UnequipItem(char, slot)
    if type(char) ~= "table" or char.isPlayer == false then
        return false, nil
    end
    if type(char.equipment) ~= "table" or char.equipment[slot] == nil then
        return false, nil
    end
    local removed = char.equipment[slot]
    char.equipment[slot] = nil
    ItemSystem.RefreshCharacter(char)
    return true, removed
end

--- Returns the item equipped in a slot (or nil).
-- @param char table or nil: character table
-- @param slot string: slot id
-- @return table or nil: equipped item instance
function ItemSystem.GetEquippedItem(char, slot)
    if type(char) ~= "table" or type(char.equipment) ~= "table" then
        return nil
    end
    return char.equipment[slot]
end

--- Returns a fresh map of equipped items keyed by slot.
-- @param char table or nil: character table
-- @return table: { [slot] = item }
function ItemSystem.GetEquippedItems(char)
    local result = {}
    if type(char) ~= "table" or type(char.equipment) ~= "table" then
        return result
    end
    for _, slot in ipairs(Items.Slots) do
        if char.equipment[slot] ~= nil then
            result[slot] = char.equipment[slot]
        end
    end
    return result
end

--- Applies the self-targeted effect of a consumable and consumes one unit from the inventory.
-- Handles heal, energy and cure; thrown damage effects are resolved by TurnSimulator/CombatSystem.
-- @param char table: character using the item
-- @param itemOrIndex table or number: consumable item or inventory index
-- @param opts table or nil: reserved options
-- @return boolean, string or nil, table: ok, rejection reason, ordered events
function ItemSystem.UseItem(char, itemOrIndex, opts)
    local events = {}
    if type(char) ~= "table" then
        return false, "Invalid character", events
    end
    local item, index = nil, nil
    if type(char.inventory) == "table" then
        item, index = Inventory.ResolveItem(char.inventory, itemOrIndex)
        if item == nil then
            return false, "Item is not in the character inventory", events
        end
    elseif type(itemOrIndex) == "table" then
        item = itemOrIndex
    else
        return false, "Character has no inventory", events
    end

    local canUse, reason = ItemSystem.CanUseItem(char, item)
    if not canUse then
        return false, reason, events
    end
    local effect = item.effect
    local itemId = item.definitionId or item.id or "unknown"

    if effect.type == "heal" then
        local maxHp = (char.derived and char.derived.maxHp) or char.hp or 0
        local before = char.hp or 0
        local amount = math.max(0, effect.amount or 0)
        char.hp = math.min(maxHp, before + amount)
        events[#events + 1] = {
            type = "itemUsed",
            actorId = char.id,
            itemId = itemId,
            effect = "heal",
            amount = char.hp - before,
            hp = char.hp,
        }
    elseif effect.type == "energy" then
        local maxEnergy = (char.derived and char.derived.maxEnergy) or char.energy or 0
        local before = char.energy or 0
        local amount = math.max(0, effect.amount or 0)
        char.energy = math.min(maxEnergy, before + amount)
        events[#events + 1] = {
            type = "itemUsed",
            actorId = char.id,
            itemId = itemId,
            effect = "energy",
            amount = char.energy - before,
            energy = char.energy,
        }
    elseif effect.type == "cure" then
        local cureSet = {}
        for _, statusId in ipairs(effect.statuses or {}) do
            cureSet[statusId] = true
        end
        local remaining = {}
        local cured = {}
        for _, status in ipairs(char.statuses or {}) do
            if cureSet[status.status] then
                cured[#cured + 1] = status.status
            else
                remaining[#remaining + 1] = status
            end
        end
        char.statuses = remaining
        for _, statusId in ipairs(cured) do
            if char.statusSources ~= nil then
                char.statusSources[statusId] = nil
            end
        end
        events[#events + 1] = {
            type = "itemUsed",
            actorId = char.id,
            itemId = itemId,
            effect = "cure",
            cured = cured,
        }
    else
        return false, "Thrown items must be used on a target", events
    end

    for _, bonus in ipairs(item.bonuses or {}) do
        if bonus.kind == "restore" then
            local key = bonus.resource
            local limit = key == "hp" and char.derived.maxHp or char.derived.maxEnergy
            local before = char[key]
            char[key] = math.min(limit, before + bonus.amount)
            events[#events + 1] = { type = "itemRestored", actorId = char.id, itemId = itemId,
                resource = key, amount = char[key] - before }
        end
    end
    if type(char.inventory) == "table" then
        Inventory.RemoveItem(char.inventory, item, 1)
    end
    ItemSystem.RefreshCharacter(char)
    return true, nil, events
end

--- Returns whether a consumable/ammo item is a thrown item (damage effect with thrown = true).
-- @param item table or nil: item instance
-- @return boolean: true when thrown
function ItemSystem.IsThrownItem(item)
    return type(item) == "table" and type(item.effect) == "table"
        and item.effect.type == "damage" and item.effect.thrown == true
end

--- Returns the consumable turn cost flag (defaults to true when undefined).
-- @param item table or nil: item instance
-- @return boolean: true when using the item consumes a turn
function ItemSystem.ConsumesTurn(item)
    if type(item) ~= "table" or type(item.effect) ~= "table" then
        return false
    end
    if item.effect.consumesTurn == nil then
        return true
    end
    return item.effect.consumesTurn == true
end

--- Returns the Direct damage type validity helper for generated items (DamageTypes list).
-- @param damageType string: candidate damage type id
-- @return boolean: true when damageType is in DamageTypes.List
function ItemSystem.IsDamageType(damageType)
    if not isNonEmptyString(damageType) then
        return false
    end
    for _, id in ipairs(DamageTypes.List) do
        if id == damageType then
            return true
        end
    end
    return false
end

--- Resolves which ammo family a weapon consumes.
-- Uses weapon.ammoType when present, otherwise infers arrow for bows/crossbows and bullet otherwise.
-- @param weapon table or nil: weapon profile
-- @return string: ammo family id ("bullet", "arrow", ...)
function ItemSystem.ResolveAmmoType(weapon)
    if type(weapon) ~= "table" then
        return "bullet"
    end
    if isNonEmptyString(weapon.ammoType) then
        return weapon.ammoType
    end
    local family = weapon.family
    if family == "bow" or family == "crossbow" then
        return "arrow"
    end
    return "bullet"
end

--- Counts available ammunition for a character and weapon (inventory stacks plus legacy pool).
-- @param char table or nil: character table
-- @param weapon table or nil: weapon profile
-- @return number, string: total available rounds and resolved ammo family
function ItemSystem.CountAvailableAmmo(char, weapon)
    local ammoType = ItemSystem.ResolveAmmoType(weapon)
    if type(char) ~= "table" then
        return 0, ammoType
    end
    local total = 0
    if type(char.inventory) == "table" then
        total = total + Inventory.CountAmmo(char.inventory, ammoType)
    end
    if not char.isPlayer and type(char.ammo) == "number" and char.ammo > 0 then
        total = total + math.floor(char.ammo)
    end
    return total, ammoType
end

--- Consumes one round of ammunition for a weapon shot.
-- Prefers a matching stack in the character inventory (deterministic first stack), falling back to
-- the NPC-only numeric pool when the inventory has no matching ammo.
-- @param char table: character firing
-- @param weapon table: weapon profile (only consumes when weapon.requiresAmmo is true)
-- @return boolean, string or nil, table or nil: ok, rejection reason, consumed ammo item snapshot (if any)
function ItemSystem.ConsumeAmmoForShot(char, weapon)
    if type(weapon) ~= "table" or weapon.requiresAmmo ~= true then
        return true, nil, nil
    end
    if type(char) ~= "table" then
        return false, "Invalid shooter", nil
    end
    local ammoType = ItemSystem.ResolveAmmoType(weapon)
    if type(char.inventory) == "table" then
        local consumed = Inventory.ConsumeAmmo(char.inventory, ammoType)
        if consumed ~= nil then
            return true, nil, consumed
        end
    end
    if not char.isPlayer and type(char.ammo) == "number" and char.ammo > 0 then
        char.ammo = char.ammo - 1
        return true, nil, nil
    end
    return false, "Not enough ammo (" .. tostring(ammoType) .. ")", nil
end

--- Copies inventory and equipment (including item stack counts) from one character to another.
-- Equipment slots keep pointing at the matching cloned inventory entry, so weight and upgrades stay
-- consistent across map transitions. Does not recalculate stats (caller refreshes the target).
-- @param source table: character whose items are copied
-- @param target table: character receiving the copies
-- @return nil
function ItemSystem.CopyItemsBetweenCharacters(source, target)
    if type(source) ~= "table" or type(target) ~= "table" then
        return
    end
    local oldInventory = source.inventory
    local newInventory = Inventory.Create({
        npc = type(oldInventory) == "table" and oldInventory.npc == true or target.isPlayer == false,
        maxWeight = type(oldInventory) == "table" and oldInventory.maxWeight or nil,
    })
    local cloneByOld = {}
    if type(oldInventory) == "table" then
        for _, oldItem in ipairs(Inventory.GetItems(oldInventory)) do
            local clone = deepCopy(oldItem)
            cloneByOld[oldItem] = clone
            newInventory.items[#newInventory.items + 1] = clone
        end
    end
    target.inventory = newInventory
    target.equipment = {}
    if type(source.equipment) == "table" then
        for _, slot in ipairs(Items.Slots) do
            local oldEquipment = source.equipment[slot]
            if oldEquipment ~= nil then
                local clone = cloneByOld[oldEquipment]
                if clone == nil then
                    clone = deepCopy(oldEquipment)
                end
                target.equipment[slot] = clone
            end
        end
    end
    if type(source.defaultWeapon) == "table" then
        target.defaultWeapon = deepCopy(source.defaultWeapon)
    end
end

return ItemSystem
