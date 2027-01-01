-- Player class definitions (Classes.txt, Ability system.txt, Player and NPCs.txt).
-- Keyed by class id for O(1) lookup; use Classes.List (ordered array) for deterministic iteration.
-- Read-only constants: do not write to these tables at runtime.
--
-- Top-level members:
--   List        : ordered array of class ids (use ipairs to iterate classes deterministically)
--   Progression : shared rules for earning and spending ability/attribute points
--   <classId>   : one entry per class id ("soldier", "mage", "monk", "priest", "illusionist")
--
-- Progression members:
--   abilityPointsPerLevel   : ability points earned each time the character gains a level
--                             (Player and NPCs.txt: "Each level gives ... one ability point")
--   attributePointsPerLevel : attribute points earned each time the character gains a level
--                             (Player and NPCs.txt: "Each level gives one attribute point ...")
--   startingAbilityPoints   : unspent ability points available at character creation, in addition to
--                             the abilities that already start at level 1 (tunable default)
--   startingAttributePoints : unspent attribute points available at character creation (tunable default)
--   unlockCost              : ability points required to unlock a level 0 ability to level 1
--   levelUpCost             : ability points required to raise a learned ability from level L to L + 1
--   maxAbilityLevel         : highest allowed ability level; 0 means uncapped (Ability system.txt requires
--                             supporting player levels above 150, so abilities are uncapped by default)
--   xpBase                  : XP required to go from level 1 to level 2 (tunable default)
--   xpLinear                : linear XP term per level already gained above 1 (tunable default)
--   xpQuadratic             : quadratic XP term (n^2 where n = level - 1) per step (tunable default).
--                             XP to go from level L to L+1 = xpBase + xpLinear*(L-1) + xpQuadratic*(L-1)^2.
--                             Quadratic growth in plain Lua doubles never overflows at levels above 150.
--   maxCharacterLevel       : highest allowed character level; 0 means uncapped (levels > 150 supported)
--
-- Class entry members (present on every class entry):
--   id                   : unique string id, equal to the key in this table
--   name                 : display name from Classes.txt
--   icon                   : UI icon asset path relative to the project root. An empty string means unassigned.
--   description          : role / flavor summary taken from Classes.txt
--   prefab               : visual/avatar prefab asset path used by PlayerController for this class.
--                          How to provide the path:
--                          * Preferred: project-relative path to the source prefab as shown in the
--                            Asset Browser / Explorer from the project root, for example
--                            "Prefabs/players/Player_Mage.prefab". Case does not matter and both
--                            "/" and "\" are accepted. The file must be saved in the project and
--                            processed by Asset Processor so its ".spawnable" product exists.
--                          * Alternative: the compiled product path relative to Cache/pc, for
--                            example "prefabs/players/player_mage.spawnable" (assetHint in Inspector).
--                          Runtime normalization: backslashes become "/", the path is lowercased
--                          and a trailing ".prefab" is replaced by ".spawnable" before
--                          PlayerController asks AssetCatalogRequestBus for the AssetId.
--                          The prefab is spawned as a child of the persistent Player entity (which
--                          keeps InputConfiguration, PlayerController and follows the camera) and
--                          replaces the level's ModelEntity when the spawn completes. Its hierarchy
--                          must be ContainerEntity -> root child holding the Actor and AnimGraph
--                          components (with a boolean "Move" parameter); see
--                          Prefabs/players/Player_Mage.prefab. If this field is "" (empty), or the
--                          path cannot be resolved, PlayerController logs one warning and keeps the
--                          ModelEntity already placed in Levels/Game/Game.prefab.
--   baseAttributes       : starting values of the 4 base attributes ("strength", "dexterity",
--                          "intelligence", "constitution"); always stored in lowercase keys and copied
--                          per character instance so class tables are never mutated (tunable defaults)
--   defaultWeapon        : signature weapon style described by Classes.txt; every field is documented below
--   startingAbilities    : ordered array of ability ids (keys of Abilities) that start at level 1 when the
--                          player chooses this class ("Some abilities start at level 1", Classes.txt)
--   unlockableAbilities  : ordered array of ability ids (keys of Abilities) that start at level 0 and must
--                          be unlocked with ability points ("more advanced abilities must be unlocked with
--                          ability points earned per level", Classes.txt). No id may appear in both lists.
--   Note: the full class ability set is startingAbilities followed by unlockableAbilities, in that order.
--   Classes.txt does not specify which exact abilities start unlocked, so startingAbilities vs
--   unlockableAbilities placement is a tunable design default.
--
-- defaultWeapon members (used by AbilitySystem to resolve weapon-bound ranges and damage bonuses):
--   family       : weapon family tag ("rifle", "wand", "bareHand")
--   icon         : UI icon asset path for the starting weapon. An empty string means unassigned.
--   minRange     : minimum attack range in hex tiles
--   maxRange     : maximum attack range in hex tiles
--   requiresAmmo : true if default attacks consume ammunition
--   damageScope  : damageBonus scope boosted by the class's weapon proficiency ability
--                  ("firearms", "wands", "bareHand" — matches Abilities damageBonus scope values)
--   damage       : base weapon damage points used by basic attacks and "percent" ability damage (tunable default)
--   damageType   : DamageTypes id dealt by the weapon ("Physical", "Magic", ...; resolves "weapon" damageType)

local Classes = {
    List = { "soldier", "mage", "monk", "priest", "illusionist" }, -- Ordered array of all playable class ids for deterministic iteration and menus

    Progression = { -- Shared point-gain and ability unlock/upgrade costs (members documented inline)
        abilityPointsPerLevel = 1,   -- 1 ability point per character level (Player and NPCs.txt)
        attributePointsPerLevel = 1, -- 1 attribute point per character level (Player and NPCs.txt)
        startingAbilityPoints = 1,   -- Unspent ability points at level 1 (tunable default)
        startingAttributePoints = 0, -- Unspent attribute points at level 1 (tunable default)
        unlockCost = 1,              -- Ability points to unlock a level 0 ability to level 1
        levelUpCost = 1,             -- Ability points to improve an ability by 1 level
        maxAbilityLevel = 0,         -- 0 = no cap, supports levels well above 150 (Ability system.txt)
        xpBase = 50,                 -- Base XP cost of a level step (tunable default)
        xpLinear = 25,               -- Linear XP cost per level above 1 (tunable default)
        xpQuadratic = 2,             -- Quadratic XP cost per (level - 1)^2 (tunable default; never overflows)
        maxCharacterLevel = 0,       -- 0 = uncapped character level (supports levels above 150)
    },

    soldier = { -- Class definition for Soldier
        id = "soldier", -- Unique class id
        name = "Soldier", -- Display name from Classes.txt
        icon = "",
        description = "Long range fighter, uses a rifle, default attacks 4-5 tiles away. Rifle requires ammo. Very item based: rifle can use different ammo types to cause fire damage or launch grenades.", -- Classes.txt
        prefab = "Prefabs/players/Player_Soldier.prefab", -- Source prefab path (see field docs at the top)
        defaultWeapon = { -- Signature weapon profile used for range and proficiency scaling (members documented inline)
            icon = "",
            family = "rifle", -- Weapon family from Classes.txt
            minRange = 4, -- Default attacks 4-5 tiles away (Classes.txt)
            maxRange = 5, -- Default attacks 4-5 tiles away (Classes.txt)
            requiresAmmo = true, -- "Rifle requires ammo" (Classes.txt)
            damageScope = "firearms", -- Boosted by the Firearms ability
            damage = 14, -- Rifle base damage per basic shot (tunable default)
            damageType = "Physical", -- Rifle bullets deal Physical damage by default (tunable default)
        },
        baseAttributes = { -- Starting attributes of a Soldier (tunable defaults; lowercase keys)
            strength = 12, -- Melee damage and carry weight
            dexterity = 10, -- Evasion and casted ability power
            intelligence = 6, -- Energy pool and regeneration
            constitution = 12, -- Health pool and regeneration
        },
        startingAbilities = { -- Abilities starting at level 1 (tunable placement)
            "firearms",    -- Firearms proficiency starts learned
            "heavy_armor", -- Cuirass protection training starts learned
            "burst",    -- Burst: fires 3 bullets at once
            "light_armor",      -- Light armor: improves clothes and leather protection
        },
        unlockableAbilities = { -- Advanced abilities unlocked with ability points (tunable placement)
            "bayonet",  -- Bayonet: close quarter attack causing bleeding            
            "headshot", -- Headshot: causes 2x damage
        },
    },

    mage = { -- Class definition for Mage
        id = "mage", -- Unique class id
        name = "Mage", -- Display name from Classes.txt
        icon = "",
        description = "This class is ability oriented.", -- Classes.txt
        prefab = "Prefabs/players/Player_Mage.prefab", -- Source prefab path (see field docs at the top)
        defaultWeapon = { -- Signature weapon profile used for range and proficiency scaling (members documented inline)
            icon = "",
            family = "wand", -- Wand user (has Wands proficiency ability)
            minRange = 1, -- Minimum wand attack range in tiles (tunable default)
            maxRange = 3, -- Maximum wand attack range in tiles (tunable default)
            requiresAmmo = false, -- Wands do not consume ammo
            damageScope = "wands", -- Boosted by the Wands ability
            damage = 8, -- Wand bolt base damage (tunable default)
            damageType = "Magic", -- Wand bolts deal Magic damage by default (tunable default)
        },
        baseAttributes = { -- Starting attributes of a Mage (tunable defaults; lowercase keys)
            strength = 6, -- Low melee strength
            dexterity = 9, -- Moderate evasion
            intelligence = 13, -- High energy pool and spell bonus
            constitution = 8, -- Moderate health pool
        },
        startingAbilities = { -- Abilities starting at level 1 (tunable placement)
            "fireball", -- Signature offensive spell available from the start
            "wands",    -- Wand damage proficiency starts learned
            "light_armor",      -- Light armor: improves clothes and leather protection
        },
        unlockableAbilities = { -- Advanced abilities unlocked with ability points (tunable placement)
            "arcane_shield",    -- Arcane shield: sustained magic barrier
            "red_ring_of_death",-- Red ring of death: high-level destructive spell
            
        },
    },

    monk = { -- Class definition for Monk
        id = "monk", -- Unique class id
        name = "Monk", -- Display name from Classes.txt
        icon = "",
        description = "Martial artist channeling inner meditation and energy; resists physical and mental attacks.", -- Summary of Monk abilities in Classes.txt
        prefab = "Prefabs/players/Player_Mage.prefab", -- No Monk avatar prefab yet: set e.g. "Prefabs/players/Player_Monk.prefab" (empty keeps ModelEntity)
        defaultWeapon = { -- Signature weapon profile used for range and proficiency scaling (members documented inline)
            icon = "",
            family = "bareHand", -- Fights bare handed (has Close Quarter Combat ability)
            minRange = 1, -- Bare-hand melee range is 1 tile
            maxRange = 1, -- Bare-hand melee range is 1 tile
            requiresAmmo = false, -- Bare hands use no ammo
            damageScope = "bareHand", -- Boosted by Close Quarter Combat
            damage = 8, -- Bare-hand strike base damage before Strength bonus (tunable default)
            damageType = "Physical", -- Unarmed strikes deal Physical damage by default (tunable default)
        },
        baseAttributes = { -- Starting attributes of a Monk (tunable defaults; lowercase keys)
            strength = 11, -- Strong melee and carry weight
            dexterity = 11, -- Good evasion
            intelligence = 9, -- Moderate energy pool
            constitution = 11, -- Good health pool
        },
        startingAbilities = { -- Abilities starting at level 1 (tunable placement)
            "meditative_punch",      -- Signature melee strike starts learned
            "close_quarter_combat",  -- Bare-hand damage passive starts learned
            "light_armor",    -- Light armor: improves clothes and leather protection
        },
        unlockableAbilities = { -- Advanced abilities unlocked with ability points (tunable placement)
            "energetic_aura", -- Energetic aura: damages surrounding enemies, radius grows every 5 levels
            "project_energy", -- Project energy: strikes beyond melee range (2 tiles)
            "iron_skin",      -- Iron skin: passive, all resistances except mental
            "balanced_mind",  -- Balanced mind: resists mental attacks
            
        },
    },

    priest = { -- Class definition for Priest
        id = "priest", -- Unique class id
        name = "Priest", -- Display name from Classes.txt
        icon = "",
        description = "Divine champion blessed with resistances and the hammer of God.", -- Summary of Priest abilities in Classes.txt
        prefab = "Prefabs/players/Player_Mage.prefab", -- No Priest avatar prefab yet: set e.g. "Prefabs/players/Player_Priest.prefab" (empty keeps ModelEntity)
        defaultWeapon = { -- Signature weapon profile used for range and proficiency scaling (members documented inline)
            icon = "",
            family = "wand", -- Wand user (has Wands proficiency ability)
            minRange = 1, -- Minimum wand attack range in tiles (tunable default)
            maxRange = 3, -- Maximum wand attack range in tiles (tunable default)
            requiresAmmo = false, -- Wands do not consume ammo
            damageScope = "wands", -- Boosted by the Wands ability
            damage = 8, -- Wand bolt base damage (tunable default)
            damageType = "Magic", -- Wand bolts deal Magic damage by default (tunable default)
        },
        baseAttributes = { -- Starting attributes of a Priest (tunable defaults; lowercase keys)
            strength = 9, -- Moderate strength
            dexterity = 8, -- Modest evasion
            intelligence = 11, -- Good energy pool and spell bonus
            constitution = 10, -- Solid health pool
        },
        startingAbilities = { -- Abilities starting at level 1 (tunable placement)
            "versatile_blessing", -- Versatile blessing: passive resistance boost starts learned
            "light_armor", -- Light armor: improves clothes and leather protection
            "wands",       -- Wands: improves wand damage
        },
        unlockableAbilities = { -- Abilities unlocked with ability points (tunable placement)
            
            "hammer_of_god",      -- Hammer of God: passive +5% damage per level starts learned
        },
    },

    illusionist = { -- Class definition for Illusionist
        id = "illusionist", -- Unique class id
        name = "Illusionist", -- Display name from Classes.txt
        icon = "",
        description = "Trickster spellcaster using magic arrows, blinding colors and paralysis.", -- Summary of Illusionist abilities in Classes.txt
        prefab = "Prefabs/players/Player_Mage.prefab", -- No Illusionist avatar prefab yet: set e.g. "Prefabs/players/Player_Illusionist.prefab" (empty keeps ModelEntity)
        defaultWeapon = { -- Signature weapon profile used for range and proficiency scaling (members documented inline)
            icon = "",
            family = "wand", -- Wand user (has Wands proficiency ability)
            minRange = 1, -- Minimum wand attack range in tiles (tunable default)
            maxRange = 3, -- Maximum wand attack range in tiles (tunable default)
            requiresAmmo = false, -- Wands do not consume ammo
            damageScope = "wands", -- Boosted by the Wands ability
            damage = 8, -- Wand bolt base damage (tunable default)
            damageType = "Magic", -- Wand bolts deal Magic damage by default (tunable default)
        },
        baseAttributes = { -- Starting attributes of an Illusionist (tunable defaults; lowercase keys)
            strength = 7, -- Low strength
            dexterity = 11, -- High evasion for a caster
            intelligence = 12, -- High energy pool and spell bonus
            constitution = 8, -- Moderate health pool
        },
        startingAbilities = { -- Abilities starting at level 1 (tunable placement)
            "magic_arrow", -- Magic arrow: ranged damage spell starts learned
            "wands",       -- Wand damage proficiency starts learned
            "light_armor",     -- Light armor: improves clothes and leather protection
        },
        unlockableAbilities = { -- Advanced abilities unlocked with ability points (tunable placement)
            "color_explosion", -- Color explosion: blinds target for 2 turns
            "paralize",        -- Paralize: target can't act for 3 turns
            
        },
    },
}

return Classes
