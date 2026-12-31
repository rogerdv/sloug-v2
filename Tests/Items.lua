-- Run from the project root with Lua 5.3 or later.
local Sim = require("Assets.Scripts.sim.TurnSimulator")
local Stats = require("Assets.Scripts.sim.CharacterStats")
local Combat = require("Assets.Scripts.sim.CombatSystem")
local Items = require("Assets.Scripts.data.Items")
local Inventory = require("Assets.Scripts.sim.Inventory")
local Gear = require("Assets.Scripts.sim.ItemSystem")

--- Find an event by type and optionally damage type.
-- @param events table: ordered action events
-- @param kind string: event type
-- @param damage string or nil: damage type
local function findEvent(events, kind, damage)
    for _, event in ipairs(events) do
        if event.type == kind and (not damage or event.damageType == damage) then
            return event
        end
    end
end

--- Add a new definition to a character and return its owned instance.
-- @param char table: carrier
-- @param id string: item definition
-- @param count number or nil: stack count
local function give(char, id, count)
    local item = assert(Gear.GenerateItem({ itemId = id }))
    assert(Inventory.AddItem(char.inventory, item, char, count))
    return char.inventory.items[#char.inventory.items]
end

for _, id in ipairs(Items.BaseItems) do
    for i, rarity in ipairs(Items.Rarities) do
        local opts = { itemId = id, seed = 56, rarity = rarity }
        local item = assert(Gear.GenerateItem(opts))
        assert(#item.bonuses == i - 1, id)
        assert(Inventory.GetStackKey(item) == Inventory.GetStackKey(Gear.GenerateItem(opts)))
    end
end
for _, id in ipairs(Items.UniqueItems) do
    local item = assert(Gear.GenerateItem({ itemId = id }))
    assert(item.unique and #item.bonuses == Items.RarityInfo[item.rarity].bonusCount)
end
for _, tier in ipairs(Items.Tiers) do
    local level = Items.TierInfo[tier].minLevel
    assert(Gear.GetTierForLevel(level) == tier)
    for seed = 1, 100 do
        local item = assert(Gear.GenerateItem({ playerLevel = level, seed = seed }))
        assert(Items.TierInfo[item.tier].minLevel <= level)
        assert(#item.bonuses == Items.RarityInfo[item.rarity].bonusCount)
    end
end

local state = Sim.CreateState({ playerClass = "soldier", lootChance = 1,
    npcSpawns = { { npcType = "spiky", col = 0, row = 4 } } })
local player, npc = state.actors[1], state.actors[2]
local bag = player.inventory
assert(Inventory.CountAmmo(bag, "bullet") == 30)
assert(npc.inventory.items[1] == npc.equipment.weapon and #npc.inventory.items == 1)
assert(not Inventory.AddItem(npc.inventory, bag.items[1], npc))
assert(not Gear.UnequipItem(npc, "weapon"))
assert(not Inventory.AddItem(bag, { weight = player.derived.maxWeight }, player))
assert(not Inventory.AddItem(bag, { stackable = true, maxStack = 0 }, player))
assert(not Sim.PlayerDropItem(state, 2, 31).ok)
assert(not Sim.PlayerDropItem(state, 2, 0.5).ok)
assert(Sim.PlayerDropItem(state, 2, 28).ok)
give(player, "arrow", 5)
assert(not Sim.PlayerSelectAmmo(state, 3).ok)
assert(not Sim.PlayerUseAbilityOnActor(state, "burst", 2).ok)
assert(state.turnNumber == 1 and Inventory.CountAmmo(bag, "bullet") == 2)
give(player, "incendiary_bullet")
assert(Sim.PlayerSelectAmmo(state, 4).ok)
npc.derived.evasionChance = 0
local burst = Sim.PlayerUseAbilityOnActor(state, "burst", 2)
assert(burst.ok and findEvent(burst.events, "damaged", "Fire"))
assert(Inventory.CountAmmo(bag, "bullet") == 0 and Inventory.CountAmmo(bag, "arrow") == 5)
npc.row = 4
assert(not Combat.BasicAttack(state, player, npc))

local robe = give(player, "cloth_robe")
assert(not Sim.PlayerEquipItem(state, robe, "head").ok)
assert(Sim.PlayerEquipItem(state, robe).ok)
local armor = Gear.GetItemResistancePercent(player, "Physical")
local ring = give(player, "copper_ring")
ring.bonuses = { { kind = "skill", abilityId = "light_armor", levels = 2 },
    { kind = "attribute", attribute = "strength", value = 2 },
    { kind = "onHitStatus", status = "bleeding", turns = 2, damagePerTurn = 1 } }
local capacity = player.derived.maxWeight
assert(Sim.PlayerEquipItem(state, ring).ok)
assert(player.derived.maxWeight == capacity + 40)
assert(Gear.GetItemResistancePercent(player, "Physical") > armor and player.sheet.levels.light_armor == 1)
assert(not Sim.PlayerEquipItem(state, give(player, "archmage_staff")).ok)
local copy = Stats.CreatePlayer({ classId = "soldier" })
Gear.CopyItemsBetweenCharacters(player, copy)
Gear.RefreshCharacter(copy)
assert(copy.equipment.ring1 ~= ring and Inventory.ResolveItem(copy.inventory, copy.equipment.ring1))
assert(copy.derived.maxWeight == player.derived.maxWeight and Inventory.CountAmmo(copy.inventory, "bullet") == 0)
give(player, "ice_bullet", 2)
npc.derived.evasionChance = 1
local ok, _, events = Combat.BasicAttack(state, player, npc)
assert(ok and findEvent(events, "evaded") and not findEvent(events, "statusApplied"))
assert(not findEvent(events, "damaged"))
assert(Sim.PlayerDropItem(state, ring).ok and player.derived.maxWeight == capacity)
npc.hp, npc.derived.evasionChance = 1, 0
local kill = Sim.PlayerBasicAttack(state, 2)
assert(kill.ok and findEvent(kill.events, "lootCollected"))
assert(Sim.PlayerDropItem(state, 1).ok and player.weapon.family == "bareHand")

local quiet = Sim.CreateState({ roster = {} })
local mage = quiet.actors[1]
mage.hp = 1
local potion = give(mage, "health_potion", 2)
assert(not Sim.PlayerUseItemOnCell(quiet, potion, 0, 1).ok)
assert(Sim.PlayerUseItemOnSelf(quiet, potion).ok and potion.count == 1 and mage.hp > 1)
mage.statuses = { { status = "poison", turnsLeft = 3, damagePerTurn = 4 } }
assert(Sim.PlayerUseItemOnSelf(quiet, give(mage, "antidote")).ok and #mage.statuses == 0)
local flask = give(mage, "acid_flask")
assert(not Sim.PlayerUseItemOnCell(quiet, flask, 0, 10).ok)
assert(Sim.PlayerUseItemOnCell(quiet, flask, 0, 2).ok and quiet.turnNumber == 4)
assert(not Inventory.ResolveItem(mage.inventory, flask))
print("Item and inventory tests passed")
