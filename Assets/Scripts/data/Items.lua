-- Item system definitions (Docs/Item system.txt).
-- Pure data module: no O3DE APIs, no globals, no mutable module state. Read-only tables;
-- runtime code never writes to these definitions (generated items are fresh copies).
--
-- Item tiers: "low", "mid", "high", "ultra". TierInfo gives the player level band where each
-- tier starts dropping. Higher player levels unlock higher tiers.
-- Item rarities: "common", "uncommon", "rare", "exceptional", "mythic".
-- RarityInfo.bonusCount is the exact number of random bonuses an item of that rarity receives:
-- common 0, uncommon 1, rare 2, exceptional 3, mythic 4.
--
-- Item types:
--   "weapon"     : damage/range profile in `weapon`; may require ammo (`ammoType`, `ammoCost`) and
--                  may be bound to a proficiency ability (`boundAbility`).
--   "armor"      : worn in `slot` ("head", "body", "hands", "feet", "back"), `armorType` is one of
--                  "clothes", "leather", "mail", "plate" (boosted by Light/Heavy armor abilities),
--                  `protections` maps DamageTypes ids to protection percentages.
--   "ring"       : equipped in ring1 or ring2; usually gains bonuses from rarity.
--   "amulet"     : equipped in the amulet slot; usually gains bonuses from rarity.
--   "ammo"       : stackable ammunition; `ammoType` ("bullet", "arrow", "grenade") and optional
--                  `extraDamageTypes` applied to the fired weapon damage.
--   "consumable" : stackable potions, scrolls and thrown flasks; `effect` describes use behavior.
--
-- Common item fields:
--   id            : unique string id, equal to the key in Definitions
--   name          : display name
--   icon          : UI icon asset path relative to the project root. An empty string means unassigned.
--   type          : one of the item types above
--   tier          : "low", "mid", "high" or "ultra"
--   rarity        : "common".."mythic" (base rarity for predefined templates; generated items roll)
--   unique        : true for predefined/unique items that are never randomly rolled
--   weight        : weight of one unit (0 is allowed)
--   price         : base gold price
--   stackable     : true when multiple copies share one inventory stack
--   maxStack      : maximum count per stack for stackable items (default 1 / unlimited-ish)
--   slot          : equipment slot for armor ("head", "body", "hands", "feet", "back")
--   armorType     : armor category for Light/Heavy armor abilities
--   protections   : map damageTypeId -> protection percentage
--   weapon        : weapon profile { family, minRange, maxRange, damage, damageType, damageTypes,
--                   damageScope, requiresAmmo, ammoType, ammoCost, boundAbility }
--   ammoType      : ammo family accepted by weapons or provided by an ammo item
--   extraDamageTypes : array of DamageTypes ids added to a weapon/ammo hit
--   effect        : consumable effect table:
--                   { type="heal", amount=... } | { type="energy", amount=... }
--                   | { type="cure", statuses={...} }
--                   | { type="damage", damageType=..., amount=..., thrown=true, minRange=..., maxRange=..., radius=... }
--   requirements  : optional equip restrictions:
--                   { classId = "soldier" } or { classIds = { ... } }, minLevel = N,
--                   attributes = { strength = 10, ... } (effective attribute must be >= value)
--   bonuses       : array of explicit bonuses for unique/predefined items
--
-- Bonus tables (generated or explicit):
--   { kind="attribute", attribute="strength", value=2 }
--   { kind="skill", abilityId="firearms", levels=1 }
--   { kind="extraDamageType", damageType="Fire", amount=3 }
--   { kind="protection", damageType="Physical", value=8 }
--   { kind="resistance", damageType="Fire", value=10 }
--   { kind="stat", stat="maxHp", value=15 } (maxHp, maxEnergy, hpRegen, energyRegen,
--                                            evasionChance, meleeBonus, spellBonus, castBonusPercent)
--   { kind="damageBonus", scope="firearms", value=10 } (scope: all/firearms/wands/bareHand)
--   { kind="onHitStatus", status="bleeding", turns=2, damagePerTurn=4 }
--
-- BonusPool entries are templates used by the random generator. Their value scales with tier:
--   value = base + perTier * tierIndex (tierIndex: low=0, mid=1, high=2, ultra=3)
-- Entries with pickAbility=true choose one ability id from Items.AbilityIds deterministically.
-- Entries with pickDamageType=true choose one DamageTypes id from Items.BonusDamageTypes.

local Abilities = require("Assets.Scripts.data.Abilities")

local Items = {
    Tiers = { "low", "mid", "high", "ultra" }, -- Ordered tier ids (lowest to highest)

    TierInfo = { -- Player-level bands for tier drops
        low = { id = "low", name = "Low", minLevel = 1, maxLevel = 9, dropWeight = 60 },
        mid = { id = "mid", name = "Mid", minLevel = 10, maxLevel = 29, dropWeight = 30 },
        high = { id = "high", name = "High", minLevel = 30, maxLevel = 59, dropWeight = 9 },
        ultra = { id = "ultra", name = "Ultra", minLevel = 60, maxLevel = 0, dropWeight = 1 },
    },

    Rarities = { "common", "uncommon", "rare", "exceptional", "mythic" }, -- Ordered rarity ids

    RarityInfo = { -- Bonus count per rarity (Item system.txt)
        common = { id = "common", name = "Common", bonusCount = 0, dropWeight = 55, priceMultiplier = 1.0 },
        uncommon = { id = "uncommon", name = "Uncommon", bonusCount = 1, dropWeight = 28, priceMultiplier = 1.5 },
        rare = { id = "rare", name = "Rare", bonusCount = 2, dropWeight = 12, priceMultiplier = 2.25 },
        exceptional = { id = "exceptional", name = "Exceptional", bonusCount = 3, dropWeight = 4.5, priceMultiplier = 3.5 },
        mythic = { id = "mythic", name = "Mythic", bonusCount = 4, dropWeight = 0.5, priceMultiplier = 6.0 },
    },

    -- Equipment slots. Rings use ring1/ring2; armor uses head/body/hands/feet/back.
    Slots = { "weapon", "head", "body", "hands", "feet", "back", "ring1", "ring2", "amulet" },

    -- Item type ids in deterministic order.
    Types = { "weapon", "armor", "ring", "amulet", "ammo", "consumable" },

    -- Ordered ability ids usable by the "skill" bonus generator (keys of data/Abilities.lua).
    AbilityIds = {
        "bayonet", "burst", "headshot", "heavy_armor", "firearms",
        "fireball", "arcane_shield", "red_ring_of_death", "light_armor", "wands",
        "meditative_punch", "energetic_aura", "project_energy", "iron_skin",
        "balanced_mind", "close_quarter_combat",
        "versatile_blessing", "hammer_of_god",
        "magic_arrow", "color_explosion", "paralize",
    },

    -- Damage types a random bonus may add on top of a Physical weapon hit.
    BonusDamageTypes = {
        "Fire", "Ice", "Lightning", "Magic", "Divine", "Nil", "Poison", "Acid", "Mental", "Meditative",
    },

    -- Ordered random bonus pool (deterministic generation: pick with Rng:Int).
    BonusPool = {
        { id = "str", kind = "attribute", attribute = "strength", base = 1, perTier = 1 },
        { id = "dex", kind = "attribute", attribute = "dexterity", base = 1, perTier = 1 },
        { id = "int", kind = "attribute", attribute = "intelligence", base = 1, perTier = 1 },
        { id = "con", kind = "attribute", attribute = "constitution", base = 1, perTier = 1 },
        { id = "skill", kind = "skill", pickAbility = true, base = 1, perTier = 0 },
        { id = "extra_fire", kind = "extraDamageType", damageType = "Fire", base = 2, perTier = 2 },
        { id = "extra_ice", kind = "extraDamageType", damageType = "Ice", base = 2, perTier = 2 },
        { id = "extra_lightning", kind = "extraDamageType", damageType = "Lightning", base = 2, perTier = 2 },
        { id = "extra_poison", kind = "extraDamageType", damageType = "Poison", base = 2, perTier = 1 },
        { id = "extra_acid", kind = "extraDamageType", damageType = "Acid", base = 2, perTier = 1 },
        { id = "extra_magic", kind = "extraDamageType", damageType = "Magic", base = 2, perTier = 2 },
        { id = "extra_divine", kind = "extraDamageType", damageType = "Divine", base = 2, perTier = 2 },
        { id = "extra_physical", kind = "extraDamageType", damageType = "Physical", base = 2, perTier = 2 },
        { id = "prot_physical", kind = "protection", damageType = "Physical", base = 4, perTier = 3 },
        { id = "prot_fire", kind = "protection", damageType = "Fire", base = 4, perTier = 3 },
        { id = "prot_ice", kind = "protection", damageType = "Ice", base = 4, perTier = 3 },
        { id = "prot_lightning", kind = "protection", damageType = "Lightning", base = 4, perTier = 3 },
        { id = "prot_magic", kind = "protection", damageType = "Magic", base = 4, perTier = 3 },
        { id = "prot_poison", kind = "protection", damageType = "Poison", base = 4, perTier = 3 },
        { id = "res_fire", kind = "resistance", damageType = "Fire", base = 4, perTier = 3 },
        { id = "res_ice", kind = "resistance", damageType = "Ice", base = 4, perTier = 3 },
        { id = "res_lightning", kind = "resistance", damageType = "Lightning", base = 4, perTier = 3 },
        { id = "res_magic", kind = "resistance", damageType = "Magic", base = 4, perTier = 3 },
        { id = "res_mental", kind = "resistance", damageType = "Mental", base = 4, perTier = 3 },
        { id = "res_poison", kind = "resistance", damageType = "Poison", base = 4, perTier = 3 },
        { id = "res_acid", kind = "resistance", damageType = "Acid", base = 4, perTier = 3 },
        { id = "stat_maxhp", kind = "stat", stat = "maxHp", base = 8, perTier = 8 },
        { id = "stat_maxenergy", kind = "stat", stat = "maxEnergy", base = 5, perTier = 5 },
        { id = "stat_hpregen", kind = "stat", stat = "hpRegen", base = 0.5, perTier = 0.5 },
        { id = "stat_energyregen", kind = "stat", stat = "energyRegen", base = 0.33, perTier = 0.33 },
        { id = "stat_evasion", kind = "stat", stat = "evasionChance", base = 0.01, perTier = 0.01 },
        { id = "stat_melee", kind = "stat", stat = "meleeBonus", base = 1, perTier = 1 },
        { id = "stat_spell", kind = "stat", stat = "spellBonus", base = 1, perTier = 1 },
        { id = "stat_cast", kind = "stat", stat = "castBonusPercent", base = 2, perTier = 2 },
        { id = "dmg_all", kind = "damageBonus", scope = "all", base = 4, perTier = 3 },
        { id = "dmg_firearms", kind = "damageBonus", scope = "firearms", base = 5, perTier = 4 },
        { id = "dmg_wands", kind = "damageBonus", scope = "wands", base = 5, perTier = 4 },
        { id = "dmg_bareHand", kind = "damageBonus", scope = "bareHand", base = 5, perTier = 4 },
        { id = "onhit_bleed", kind = "onHitStatus", status = "bleeding", base = 2, perTier = 0, damageBase = 3, damagePerTier = 1 },
        { id = "onhit_blind", kind = "onHitStatus", status = "blind", base = 1, perTier = 0, damageBase = 0, damagePerTier = 0 },
        { id = "onhit_paralyze", kind = "onHitStatus", status = "paralyzed", base = 1, perTier = 0, damageBase = 0, damagePerTier = 0 },
    },

    -- Ordered list of all item definition ids (base templates first, then unique items).
    List = {},
    BaseItems = {},
    UniqueItems = {},

    Definitions = {},
}

-- Helper local to register a definition without repeating List bookkeeping.
-- @param definition table: item definition with an id
-- @param isUnique boolean: true for unique/predefined items
local function register(definition, isUnique)
    definition.unique = isUnique == true
    Items.Definitions[definition.id] = definition
    Items.List[#Items.List + 1] = definition.id
    if definition.unique then
        Items.UniqueItems[#Items.UniqueItems + 1] = definition.id
    else
        Items.BaseItems[#Items.BaseItems + 1] = definition.id
    end
end

-- ===================== Base weapons =====================
register({
    id = "training_wand", name = "Training Wand", type = "weapon", tier = "low", rarity = "common",
    icon = "",
    weight = 1.0, price = 15,
    weapon = {
        family = "wand", minRange = 1, maxRange = 3, damage = 6, damageType = "Magic",
        damageTypes = { { damageType = "Magic", amount = 6 } },
        damageScope = "wands", requiresAmmo = false, ammoCost = 0, boundAbility = "wands",
    },
})
register({
    id = "oak_staff", name = "Oak Staff", type = "weapon", tier = "low", rarity = "common",
    icon = "",
    weight = 2.5, price = 20,
    weapon = {
        family = "staff", minRange = 1, maxRange = 2, damage = 8, damageType = "Physical",
        damageTypes = { { damageType = "Physical", amount = 8 } },
        damageScope = "wands", requiresAmmo = false, ammoCost = 0, boundAbility = "wands",
    },
})
register({
    id = "iron_sword", name = "Iron Sword", type = "weapon", tier = "low", rarity = "common",
    icon = "",
    weight = 3.0, price = 35,
    weapon = {
        family = "sword", minRange = 1, maxRange = 1, damage = 9, damageType = "Physical",
        damageTypes = { { damageType = "Physical", amount = 9 } },
        damageScope = "bareHand", requiresAmmo = false, ammoCost = 0, boundAbility = "close_quarter_combat",
    },
})
register({
    id = "hunting_bow", name = "Hunting Bow", type = "weapon", tier = "low", rarity = "common",
    icon = "",
    weight = 2.0, price = 40,
    weapon = {
        family = "bow", minRange = 2, maxRange = 4, damage = 8, damageType = "Physical",
        damageTypes = { { damageType = "Physical", amount = 8 } },
        damageScope = "firearms", requiresAmmo = true, ammoType = "arrow", ammoCost = 1, boundAbility = "firearms",
    },
})
register({
    id = "musket", name = "Musket", type = "weapon", tier = "mid", rarity = "common",
    icon = "",
    weight = 4.0, price = 75,
    weapon = {
        family = "musket", minRange = 4, maxRange = 5, damage = 16, damageType = "Physical",
        damageTypes = { { damageType = "Physical", amount = 16 } },
        damageScope = "firearms", requiresAmmo = true, ammoType = "bullet", ammoCost = 1, boundAbility = "firearms",
    },
})
register({
    id = "blunderbuss", name = "Blunderbuss", type = "weapon", tier = "mid", rarity = "common",
    icon = "",
    weight = 4.5, price = 80,
    weapon = {
        family = "blunderbuss", minRange = 1, maxRange = 2, damage = 14, damageType = "Physical",
        damageTypes = { { damageType = "Physical", amount = 14 } },
        damageScope = "firearms", requiresAmmo = true, ammoType = "bullet", ammoCost = 1, boundAbility = "firearms",
    },
})
register({
    id = "crossbow", name = "Crossbow", type = "weapon", tier = "mid", rarity = "common",
    icon = "",
    weight = 3.5, price = 70,
    weapon = {
        family = "crossbow", minRange = 2, maxRange = 4, damage = 13, damageType = "Physical",
        damageTypes = { { damageType = "Physical", amount = 13 } },
        damageScope = "firearms", requiresAmmo = true, ammoType = "arrow", ammoCost = 1, boundAbility = "firearms",
    },
})
register({
    id = "fire_wand", name = "Fire Wand", type = "weapon", tier = "mid", rarity = "common",
    icon = "",
    weight = 1.0, price = 70,
    weapon = {
        family = "wand", minRange = 1, maxRange = 3, damage = 10, damageType = "Fire",
        damageTypes = { { damageType = "Fire", amount = 10 } },
        damageScope = "wands", requiresAmmo = false, ammoCost = 0, boundAbility = "wands",
    },
})
register({
    id = "great_axe", name = "Great Axe", type = "weapon", tier = "high", rarity = "common",
    icon = "",
    weight = 6.0, price = 140,
    weapon = {
        family = "axe", minRange = 1, maxRange = 1, damage = 20, damageType = "Physical",
        damageTypes = { { damageType = "Physical", amount = 20 } },
        damageScope = "bareHand", requiresAmmo = false, ammoCost = 0, boundAbility = "close_quarter_combat",
    },
})
register({
    id = "runic_wand", name = "Runic Wand", type = "weapon", tier = "high", rarity = "common",
    icon = "",
    weight = 1.0, price = 150,
    weapon = {
        family = "wand", minRange = 1, maxRange = 3, damage = 16, damageType = "Magic",
        damageTypes = { { damageType = "Magic", amount = 16 } },
        damageScope = "wands", requiresAmmo = false, ammoCost = 0, boundAbility = "wands",
    },
})
register({
    id = "storm_arbalest", name = "Storm Arbalest", type = "weapon", tier = "ultra", rarity = "common",
    icon = "",
    weight = 3.0, price = 320,
    weapon = {
        family = "crossbow", minRange = 2, maxRange = 5, damage = 24, damageType = "Lightning",
        damageTypes = { { damageType = "Lightning", amount = 14 }, { damageType = "Physical", amount = 10 } },
        damageScope = "firearms", requiresAmmo = true, ammoType = "arrow", ammoCost = 1, boundAbility = "firearms",
    },
})
register({
    id = "void_scepter", name = "Void Scepter", type = "weapon", tier = "ultra", rarity = "common",
    icon = "",
    weight = 1.5, price = 340,
    weapon = {
        family = "wand", minRange = 1, maxRange = 4, damage = 23, damageType = "Nil",
        damageTypes = { { damageType = "Nil", amount = 23 } },
        damageScope = "wands", requiresAmmo = false, ammoCost = 0, boundAbility = "wands",
    },
})

-- ===================== Base armor =====================
register({
    id = "cloth_robe", name = "Cloth Robe", type = "armor", tier = "low", rarity = "common",
    icon = "",
    slot = "body", armorType = "clothes", weight = 1.5, price = 15,
    protections = { Physical = 3 },
})
register({
    id = "leather_cap", name = "Leather Cap", type = "armor", tier = "low", rarity = "common",
    icon = "",
    slot = "head", armorType = "leather", weight = 0.5, price = 12,
    protections = { Physical = 2 },
})
register({
    id = "leather_armor", name = "Leather Armor", type = "armor", tier = "low", rarity = "common",
    icon = "",
    slot = "body", armorType = "leather", weight = 3.0, price = 30,
    protections = { Physical = 5 },
})
register({
    id = "leather_gloves", name = "Leather Gloves", type = "armor", tier = "low", rarity = "common",
    icon = "",
    slot = "hands", armorType = "leather", weight = 0.5, price = 10,
    protections = { Physical = 2 },
})
register({
    id = "leather_boots", name = "Leather Boots", type = "armor", tier = "low", rarity = "common",
    icon = "",
    slot = "feet", armorType = "leather", weight = 1.0, price = 12,
    protections = { Physical = 2 },
})
register({
    id = "traveler_cape", name = "Traveler Cape", type = "armor", tier = "low", rarity = "common",
    icon = "",
    slot = "back", armorType = "clothes", weight = 0.8, price = 14,
    protections = { Physical = 2, Fire = 1 },
})
register({
    id = "chainmail", name = "Chainmail", type = "armor", tier = "mid", rarity = "common",
    icon = "",
    slot = "body", armorType = "mail", weight = 6.0, price = 75,
    protections = { Physical = 10, Fire = 2 },
    requirements = { minLevel = 10 },
})
register({
    id = "iron_helmet", name = "Iron Helmet", type = "armor", tier = "mid", rarity = "common",
    icon = "",
    slot = "head", armorType = "mail", weight = 1.5, price = 40,
    protections = { Physical = 6, Mental = 2 },
    requirements = { minLevel = 10 },
})
register({
    id = "wizard_hat", name = "Wizard Hat", type = "armor", tier = "mid", rarity = "common",
    icon = "",
    slot = "head", armorType = "clothes", weight = 0.4, price = 45,
    protections = { Magic = 5, Mental = 3 },
})
register({
    id = "silk_robe", name = "Silk Robe", type = "armor", tier = "high", rarity = "common",
    icon = "",
    slot = "body", armorType = "clothes", weight = 1.2, price = 140,
    protections = { Physical = 4, Magic = 8, Fire = 4, Ice = 4 },
    requirements = { minLevel = 30 },
})
register({
    id = "plate_cuirass", name = "Plate Cuirass", type = "armor", tier = "high", rarity = "common",
    icon = "",
    slot = "body", armorType = "plate", weight = 8.0, price = 180,
    protections = { Physical = 16, Fire = 3 },
    requirements = { minLevel = 30, attributes = { strength = 12 } },
})
register({
    id = "plate_gauntlets", name = "Plate Gauntlets", type = "armor", tier = "high", rarity = "common",
    icon = "",
    slot = "hands", armorType = "plate", weight = 1.5, price = 70,
    protections = { Physical = 6 },
    requirements = { minLevel = 30, attributes = { strength = 10 } },
})
register({
    id = "plate_boots", name = "Plate Boots", type = "armor", tier = "high", rarity = "common",
    icon = "",
    slot = "feet", armorType = "plate", weight = 2.0, price = 70,
    protections = { Physical = 6 },
    requirements = { minLevel = 30, attributes = { strength = 10 } },
})
register({
    id = "archmage_robe", name = "Archmage Robe", type = "armor", tier = "ultra", rarity = "common",
    icon = "",
    slot = "body", armorType = "clothes", weight = 1.0, price = 320,
    protections = { Physical = 6, Magic = 12, Fire = 8, Ice = 8, Lightning = 8 },
    requirements = { minLevel = 60, attributes = { intelligence = 15 } },
})
register({
    id = "dragon_plate", name = "Dragon Plate", type = "armor", tier = "ultra", rarity = "common",
    icon = "",
    slot = "body", armorType = "plate", weight = 7.0, price = 360,
    protections = { Physical = 22, Fire = 18, Ice = 6 },
    requirements = { minLevel = 60, attributes = { strength = 16, constitution = 14 } },
})

-- ===================== Base rings =====================
register({
    id = "copper_ring", name = "Copper Ring", type = "ring", tier = "low", rarity = "common",
    icon = "",
    weight = 0.05, price = 20,
})
register({
    id = "gold_ring", name = "Gold Ring", type = "ring", tier = "mid", rarity = "common",
    icon = "",
    weight = 0.05, price = 55,
})
register({
    id = "platinum_ring", name = "Platinum Ring", type = "ring", tier = "high", rarity = "common",
    icon = "",
    weight = 0.05, price = 130,
})

-- ===================== Base amulets =====================
register({
    id = "bone_amulet", name = "Bone Amulet", type = "amulet", tier = "low", rarity = "common",
    icon = "",
    weight = 0.2, price = 25,
})
register({
    id = "silver_amulet", name = "Silver Amulet", type = "amulet", tier = "mid", rarity = "common",
    icon = "",
    weight = 0.2, price = 65,
})
register({
    id = "star_amulet", name = "Star Amulet", type = "amulet", tier = "high", rarity = "common",
    icon = "",
    weight = 0.2, price = 150,
})

-- ===================== Base ammo =====================
register({
    id = "bullet", name = "Bullet", type = "ammo", tier = "low", rarity = "common",
    icon = "",
    weight = 0.01, price = 1, stackable = true, maxStack = 999, ammoType = "bullet",
})
register({
    id = "incendiary_bullet", name = "Incendiary Bullet", type = "ammo", tier = "mid", rarity = "common",
    icon = "",
    weight = 0.01, price = 3, stackable = true, maxStack = 999, ammoType = "bullet",
    extraDamageTypes = { "Fire" },
})
register({
    id = "ice_bullet", name = "Ice Bullet", type = "ammo", tier = "mid", rarity = "common",
    icon = "",
    weight = 0.01, price = 3, stackable = true, maxStack = 999, ammoType = "bullet",
    extraDamageTypes = { "Ice" },
})
register({
    id = "arrow", name = "Arrow", type = "ammo", tier = "low", rarity = "common",
    icon = "",
    weight = 0.01, price = 1, stackable = true, maxStack = 999, ammoType = "arrow",
})
register({
    id = "grenade", name = "Grenade", type = "ammo", tier = "mid", rarity = "common",
    icon = "",
    weight = 1.0, price = 25, stackable = true, maxStack = 20, ammoType = "grenade",
    effect = { type = "damage", damageType = "Physical", amount = 25, thrown = true, minRange = 1, maxRange = 4, radius = 1, consumesTurn = true },
})

-- ===================== Base consumables =====================
register({
    id = "health_potion", name = "Health Potion", type = "consumable", tier = "low", rarity = "common",
    icon = "",
    weight = 0.5, price = 15, stackable = true, maxStack = 99,
    effect = { type = "heal", amount = 30, consumesTurn = true },
})
register({
    id = "greater_health_potion", name = "Greater Health Potion", type = "consumable", tier = "mid", rarity = "common",
    icon = "",
    weight = 0.5, price = 40, stackable = true, maxStack = 99,
    effect = { type = "heal", amount = 70, consumesTurn = true },
})
register({
    id = "energy_potion", name = "Energy Potion", type = "consumable", tier = "low", rarity = "common",
    icon = "",
    weight = 0.5, price = 15, stackable = true, maxStack = 99,
    effect = { type = "energy", amount = 20, consumesTurn = true },
})
register({
    id = "antidote", name = "Antidote", type = "consumable", tier = "low", rarity = "common",
    icon = "",
    weight = 0.2, price = 12, stackable = true, maxStack = 99,
    effect = { type = "cure", statuses = { "poison", "bleeding" }, consumesTurn = true },
})
register({
    id = "poison_flask", name = "Poison Flask", type = "consumable", tier = "low", rarity = "common",
    icon = "",
    weight = 0.5, price = 18, stackable = true, maxStack = 50,
    effect = { type = "damage", damageType = "Poison", amount = 12, thrown = true, minRange = 1, maxRange = 3, radius = 1, consumesTurn = true },
})
register({
    id = "acid_flask", name = "Acid Flask", type = "consumable", tier = "mid", rarity = "common",
    icon = "",
    weight = 0.5, price = 28, stackable = true, maxStack = 50,
    effect = { type = "damage", damageType = "Acid", amount = 18, thrown = true, minRange = 1, maxRange = 3, radius = 1, consumesTurn = true },
})
register({
    id = "scroll_of_fire", name = "Scroll of Fire", type = "consumable", tier = "mid", rarity = "common",
    icon = "",
    weight = 0.1, price = 35, stackable = true, maxStack = 50,
    effect = { type = "damage", damageType = "Fire", amount = 22, thrown = true, minRange = 1, maxRange = 4, radius = 1, consumesTurn = true },
})

-- ===================== Unique / predefined items =====================
register({
    id = "flamebrand", name = "Flamebrand", type = "weapon", tier = "high", rarity = "exceptional",
    icon = "",
    weight = 3.5, price = 420,
    weapon = {
        family = "sword", minRange = 1, maxRange = 1, damage = 18, damageType = "Physical",
        damageTypes = { { damageType = "Physical", amount = 12 }, { damageType = "Fire", amount = 6 } },
        damageScope = "bareHand", requiresAmmo = false, ammoCost = 0, boundAbility = "close_quarter_combat",
    },
    bonuses = {
        { kind = "extraDamageType", damageType = "Fire", amount = 5 },
        { kind = "damageBonus", scope = "bareHand", value = 10 },
        { kind = "onHitStatus", status = "bleeding", turns = 3, damagePerTurn = 4 },
    },
    requirements = { classId = "soldier", minLevel = 15 },
}, true)
register({
    id = "archmage_staff", name = "Archmage Staff", type = "weapon", tier = "high", rarity = "exceptional",
    icon = "",
    weight = 1.5, price = 450,
    weapon = {
        family = "staff", minRange = 1, maxRange = 3, damage = 17, damageType = "Magic",
        damageTypes = { { damageType = "Magic", amount = 13 }, { damageType = "Lightning", amount = 4 } },
        damageScope = "wands", requiresAmmo = false, ammoCost = 0, boundAbility = "wands",
    },
    bonuses = {
        { kind = "skill", abilityId = "fireball", levels = 2 },
        { kind = "attribute", attribute = "intelligence", value = 3 },
        { kind = "stat", stat = "maxEnergy", value = 15 },
    },
    requirements = { classId = "mage", minLevel = 20, attributes = { intelligence = 14 } },
}, true)
register({
    id = "serpent_ring", name = "Ring of the Serpent", type = "ring", tier = "mid", rarity = "rare",
    icon = "",
    weight = 0.05, price = 220,
    bonuses = {
        { kind = "resistance", damageType = "Poison", value = 20 },
        { kind = "onHitStatus", status = "bleeding", turns = 2, damagePerTurn = 3 },
    },
    requirements = { attributes = { dexterity = 9 } },
}, true)
register({
    id = "guardian_amulet", name = "Guardian Amulet", type = "amulet", tier = "mid", rarity = "rare",
    icon = "",
    weight = 0.3, price = 240,
    bonuses = {
        { kind = "protection", damageType = "Physical", value = 10 },
        { kind = "stat", stat = "maxHp", value = 20 },
    },
    requirements = { minLevel = 10 },
}, true)
register({
    id = "infinity_ring", name = "Infinity Ring", type = "ring", tier = "ultra", rarity = "mythic",
    icon = "",
    weight = 0.05, price = 1500,
    bonuses = {
        { kind = "attribute", attribute = "intelligence", value = 5 },
        { kind = "resistance", damageType = "Magic", value = 25 },
        { kind = "stat", stat = "maxEnergy", value = 40 },
        { kind = "damageBonus", scope = "all", value = 15 },
    },
    requirements = { classId = "mage", minLevel = 60 },
}, true)

return Items
