-- Pure inventory container logic (Docs/Item system.txt).
-- Pure module: no O3DE APIs, no globals, no mutable module-level state, no math.random.
--
-- Inventory table ("inventory"):
--   items       : ordered array of item instances (stackable items carry a `count` field >= 1)
--   npc         : true for NPC inventories (only their single equipped weapon is allowed)
--   maxWeight   : optional standalone weight limit; player/NPC inventories derive it from the
--                 carrier's effective Strength (CharacterStats maxWeight = strength * 20)
--
-- Weight rules:
--   * The player inventory is limited only by weight (no slot count).
--   * Equipped items stay in the inventory array; equipment slots only reference the same tables,
--     so their weight always counts toward the carry limit.
--   * NPC inventories are restricted to a single weapon item and nothing else.

local Inventory = {}

--- Copy mutable profiles and bonus tables independently for each owned item.
-- @param value any: plain item data
-- @return any: private copy of the value
local function copyValue(value)
    if type(value) ~= "table" then return value end
    local copy = {}
    for key, entry in pairs(value) do
        copy[key] = copyValue(entry)
    end
    return copy
end

--- Returns whether a value is a non-empty string.
-- @param value any: value to test
-- @return boolean: true for non-empty strings
local function isNonEmptyString(value)
    return type(value) == "string" and value ~= ""
end

--- Returns a deterministic signature for an item stack: same definition, tier, rarity and bonuses.
-- @param item table: item instance
-- @return string: comparable stack key
local function stackKey(item)
    local parts = {
        tostring(item.definitionId or item.id or ""),
        tostring(item.tier or ""),
        tostring(item.rarity or ""),
    }
    local bonuses = item.bonuses
    if type(bonuses) == "table" then
        for index, bonus in ipairs(bonuses) do
            parts[#parts + 1] = tostring(index)
            if type(bonus) == "table" then
                local keys = {}
                for key in pairs(bonus) do
                    keys[#keys + 1] = tostring(key)
                end
                table.sort(keys)
                for _, key in ipairs(keys) do
                    parts[#parts + 1] = key .. "=" .. tostring(bonus[key])
                end
            else
                parts[#parts + 1] = tostring(bonus)
            end
        end
    end
    return table.concat(parts, "|")
end

--- Maximum carry weight of a character: derived.maxWeight/maxCarryWeight or floor(Str * 20).
-- @param char table or nil: carrier character
-- @return number: maximum carry weight (math.huge when no character limit is known)
function Inventory.GetMaxWeight(char)
    if type(char) ~= "table" then
        return math.huge
    end
    local derived = char.derived
    if type(derived) == "table" then
        local limit = derived.maxWeight or derived.maxCarryWeight
        if type(limit) == "number" then
            return limit
        end
    end
    local base = char.baseAttributes and char.baseAttributes.strength or nil
    if type(base) == "number" then
        local modifier = char.attributeModifiers and char.attributeModifiers.strength or 0
        return math.max(0, math.floor(math.max(1, math.floor(base + modifier)) * 20))
    end
    return math.huge
end

--- Creates an empty inventory container.
-- @param opts table or nil: optional { maxWeight = number }
-- @return table: new inventory table
function Inventory.Create(opts)
    local options = opts or {}
    return {
        items = {},
        npc = options.npc == true,
        maxWeight = options.maxWeight,
    }
end

--- Creates an NPC inventory containing only the given equipped weapon item.
-- @param weaponItem table or nil: weapon item instance carried by the NPC
-- @return table: new inventory table flagged as npc
function Inventory.CreateForNpc(weaponItem)
    local inventory = {
        items = {},
        npc = true,
        maxWeight = nil,
    }
    if type(weaponItem) == "table" then
        local copy = copyValue(weaponItem)
        copy.count = 1
        inventory.items[1] = copy
    end
    return inventory
end

--- Returns the item array of an inventory (empty array when invalid).
-- @param inventory table or nil: inventory table
-- @return table: ordered item array
function Inventory.GetItems(inventory)
    if type(inventory) ~= "table" or type(inventory.items) ~= "table" then
        return {}
    end
    return inventory.items
end

--- Returns how many copies of an item stack are stored (default 1 for non-stackable items).
-- @param item table: item instance
-- @return number: stack count >= 1
function Inventory.GetItemCount(item)
    if type(item) ~= "table" then
        return 0
    end
    local count = item.count
    if type(count) ~= "number" or count < 1 then
        return 1
    end
    return math.floor(count)
end

--- Returns total inventory weight (sum of weight * count of every stored item).
-- @param inventory table or nil: inventory table
-- @return number: total weight >= 0
function Inventory.GetTotalWeight(inventory)
    local total = 0.0
    for _, item in ipairs(Inventory.GetItems(inventory)) do
        local weight = item.weight or 0
        if type(weight) == "number" then
            total = total + weight * Inventory.GetItemCount(item)
        end
    end
    return total
end

--- Returns the effective weight limit for an inventory and optional carrier.
-- @param inventory table or nil: inventory table
-- @param char table or nil: carrier character (determines Strength-based max weight)
-- @return number: weight limit (math.huge when unlimited)
function Inventory.GetWeightLimit(inventory, char)
    if type(inventory) == "table" and type(inventory.maxWeight) == "number" then
        return inventory.maxWeight
    end
    return Inventory.GetMaxWeight(char)
end

--- Returns remaining free weight capacity.
-- @param inventory table or nil: inventory table
-- @param char table or nil: carrier character
-- @return number: free capacity >= 0 (or 0 when over limit is clamped in callers)
function Inventory.GetRemainingCapacity(inventory, char)
    return Inventory.GetWeightLimit(inventory, char) - Inventory.GetTotalWeight(inventory)
end

--- Computes the weight of an item stack that would be added.
-- @param item table: item instance
-- @param count number or nil: number of units (default item.count or 1)
-- @return number: added weight
function Inventory.GetStackWeight(item, count)
    if type(item) ~= "table" then
        return 0
    end
    local units = count
    if type(units) ~= "number" then
        units = Inventory.GetItemCount(item)
    end
    return (item.weight or 0) * units
end

--- Returns the key used to merge stackable items (definition + rarity/bonus signature).
-- @param item table: item instance
-- @return string: deterministic stack key
function Inventory.GetStackKey(item)
    return stackKey(item)
end

--- Checks whether an item stack can be added to an inventory (type, NPC limits, weight).
-- @param inventory table: target inventory
-- @param item table: item instance to add
-- @param char table or nil: carrier character whose weight limit applies
-- @param count number or nil: units to add (default item.count or 1)
-- @return boolean, string or nil: true when it fits, otherwise false plus reason
function Inventory.CanAddItem(inventory, item, char, count)
    if type(inventory) ~= "table" or type(item) ~= "table" then
        return false, "Invalid inventory or item"
    end
    local units = count
    if type(units) ~= "number" then
        units = Inventory.GetItemCount(item)
    end
    if type(units) ~= "number" or units < 1 or units % 1 ~= 0 then
        return false, "Invalid item count"
    end
    if item.stackable and item.maxStack ~= nil and
        (type(item.maxStack) ~= "number" or item.maxStack < 1 or item.maxStack % 1 ~= 0) then
        return false, "Invalid stack size"
    end

    local isNpc = inventory.npc == true or (type(char) == "table" and char.isPlayer == false)
    if isNpc then
        if item.type ~= "weapon" or units ~= 1 then
            return false, "NPCs can only carry their equipped weapon"
        end
        for _, existing in ipairs(inventory.items or {}) do
            if existing.type == "weapon" then
                return false, "NPC already has an equipped weapon"
            end
        end
    end

    local addedWeight = Inventory.GetStackWeight(item, units)
    local total = Inventory.GetTotalWeight(inventory)
    local limit = Inventory.GetWeightLimit(inventory, char)
    if total + addedWeight > limit + 1e-9 then
        return false, "Not enough carry weight"
    end
    return true, nil
end

--- Adds an item stack to an inventory, merging into an existing compatible stack when stackable.
-- Does not exceed weight limits and enforces the NPC single-weapon rule.
-- @param inventory table: target inventory
-- @param item table: item instance to add (not mutated except a fresh count default)
-- @param char table or nil: carrier character whose weight limit applies
-- @param count number or nil: units to add (default item.count or 1)
-- @return boolean, string or nil: true on success, otherwise false plus reason
function Inventory.AddItem(inventory, item, char, count)
    local canAdd, reason = Inventory.CanAddItem(inventory, item, char, count)
    if not canAdd then
        return false, reason
    end

    local units = count
    if type(units) ~= "number" then
        units = Inventory.GetItemCount(item)
    end
    units = math.floor(units)

    if item.stackable == true then
        local key = stackKey(item)
        local maxStack = item.maxStack or 999
        local remaining = units
        -- Merge into compatible existing stacks first (deterministic inventory order).
        for _, existing in ipairs(inventory.items) do
            if remaining <= 0 then
                break
            end
            if existing.stackable == true and stackKey(existing) == key then
                local space = maxStack - Inventory.GetItemCount(existing)
                if space > 0 then
                    local moved = math.min(space, remaining)
                    existing.count = Inventory.GetItemCount(existing) + moved
                    remaining = remaining - moved
                end
            end
        end
        -- Put any leftover into new stacks.
        while remaining > 0 do
            local moved = math.min(maxStack, remaining)
            local stack = copyValue(item)
            stack.count = moved
            inventory.items[#inventory.items + 1] = stack
            remaining = remaining - moved
        end
        return true, nil
    end

    -- Non-stackable items: one entry each (units > 1 creates independent copies).
    for _ = 1, units do
        local entry = copyValue(item)
        entry.count = 1
        inventory.items[#inventory.items + 1] = entry
    end
    return true, nil
end

--- Finds the first item matching a definition id (deterministic inventory order).
-- @param inventory table or nil: inventory table
-- @param definitionId string: item definition id
-- @return table or nil, number or nil: item instance and its array index
function Inventory.FindItem(inventory, definitionId)
    if not isNonEmptyString(definitionId) then
        return nil, nil
    end
    for index, item in ipairs(Inventory.GetItems(inventory)) do
        if item.definitionId == definitionId or item.id == definitionId then
            return item, index
        end
    end
    return nil, nil
end

--- Finds every item matching a definition id in order.
-- @param inventory table or nil: inventory table
-- @param definitionId string: item definition id
-- @return table: array of { item = table, index = number }
function Inventory.FindAll(inventory, definitionId)
    local result = {}
    for index, item in ipairs(Inventory.GetItems(inventory)) do
        if item.definitionId == definitionId or item.id == definitionId then
            result[#result + 1] = { item = item, index = index }
        end
    end
    return result
end

--- Resolves an item reference (item table or numeric array index) to item table and index.
-- @param inventory table or nil: inventory table
-- @param itemOrIndex table or number: item table or 1-based index
-- @return table or nil, number or nil: item instance and current array index
function Inventory.ResolveItem(inventory, itemOrIndex)
    local items = Inventory.GetItems(inventory)
    if type(itemOrIndex) == "number" then
        local item = items[itemOrIndex]
        if item ~= nil then
            return item, itemOrIndex
        end
        return nil, nil
    end
    if type(itemOrIndex) == "table" then
        for index, item in ipairs(items) do
            if item == itemOrIndex then
                return item, index
            end
        end
    end
    return nil, nil
end

--- Removes units of an item from the inventory.
-- @param inventory table: inventory table
-- @param itemOrIndex table or number: item instance or array index
-- @param count number or nil: units to remove; nil removes the whole stack/entry
-- @return boolean, number: true when removed, plus number of units removed
function Inventory.RemoveItem(inventory, itemOrIndex, count)
    local item, index = Inventory.ResolveItem(inventory, itemOrIndex)
    if item == nil or index == nil then
        return false, 0
    end
    local stored = Inventory.GetItemCount(item)
    local removeCount = count
    if removeCount == nil then
        removeCount = stored
    end
    if type(removeCount) ~= "number" or removeCount < 1 or removeCount > stored or removeCount % 1 ~= 0 then
        return false, 0
    end

    if item.stackable == true and stored > removeCount then
        item.count = stored - removeCount
        return true, removeCount
    end
    table.remove(inventory.items, index)
    return true, removeCount
end

--- Consumes one unit of ammunition matching an ammo family from the inventory.
-- Scans the inventory in order, so the first compatible stack (e.g. incendiary bullets before
-- normal bullets if listed first) is used deterministically.
-- @param inventory table or nil: inventory table
-- @param ammoType string or nil: required ammo family (e.g. "bullet", "arrow"); nil accepts any ammo
-- @return table or nil, number: consumed ammo item snapshot (or nil) and remaining units total
function Inventory.ConsumeAmmo(inventory, ammoType)
    local items = Inventory.GetItems(inventory)
    for index, item in ipairs(items) do
        if item.type == "ammo" and (ammoType == nil or item.ammoType == ammoType) then
            local consumed = {}
            for field, value in pairs(item) do
                consumed[field] = value
            end
            consumed.count = 1
            Inventory.RemoveItem(inventory, item, 1)
            local total = 0
            for _, entry in ipairs(items) do
                if entry.type == "ammo" and (ammoType == nil or entry.ammoType == ammoType) then
                    total = total + Inventory.GetItemCount(entry)
                end
            end
            return consumed, total
        end
    end
    return nil, 0
end

--- Counts total units of ammo in inventory, optionally restricted to one ammo type.
-- @param inventory table or nil: inventory table
-- @param ammoType string or nil: required ammo family
-- @return number: total units
function Inventory.CountAmmo(inventory, ammoType)
    local total = 0
    for _, item in ipairs(Inventory.GetItems(inventory)) do
        if item.type == "ammo" and (ammoType == nil or item.ammoType == ammoType) then
            total = total + Inventory.GetItemCount(item)
        end
    end
    return total
end

--- Returns total price of every item stack in the inventory.
-- @param inventory table or nil: inventory table
-- @return number: total price >= 0
function Inventory.GetTotalPrice(inventory)
    local total = 0.0
    for _, item in ipairs(Inventory.GetItems(inventory)) do
        total = total + (item.price or 0) * Inventory.GetItemCount(item)
    end
    return total
end

return Inventory
