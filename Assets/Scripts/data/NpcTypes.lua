-- NPC type definitions (Player and NPCs.txt).
-- NPCs do NOT have a class: each NPC has a type from this table and a set of abilities with exact levels.
-- Keyed by npcType id for O(1) lookup; use NpcTypes.List (ordered array) for deterministic iteration.
-- Read-only constants: do not write to these tables at runtime.
--
-- NpcTypes members:
--   List       : ordered array of all npcType ids (use ipairs to iterate deterministically)
--   <npcTypeId>: definition table for one NPC type ("spiky", "mindkicker")
--
-- NPC type entry members:
--   id             : unique string id, equal to the key in this table
--   name           : display name
--   description    : short flavor / behavior summary
--   startingLevel  : character level at spawn (1 or higher). When > 1, CharacterStats grants
--                    startingLevel - 1 levels through AbilitySystem.GrantLevels and then resets unspent
--                    attributePoints and abilityPoints to 0, because an NPC's stats come from baseAttributes
--                    below and its abilities use EXACTLY the levels declared in abilities (tunable default)
--   xpReward       : experience points awarded to the player when this NPC is killed (tunable default)
--   baseAttributes : map of the 4 base attributes in lowercase keys: strength, dexterity, intelligence,
--                    constitution. Derived stats (HP, energy, regeneration, evasion, mental resistance,
--                    melee/spell bonuses) are always computed from these via sim/CharacterStats.lua.
--   weapon         : equipped weapon profile (copied per NPC instance):
--                      family       : weapon family tag
--                      icon         : UI icon asset path for the weapon. An empty string means unassigned.
--                      minRange     : minimum attack range in hex tiles (mindkicker head kick = 1)
--                      maxRange     : maximum attack range in hex tiles
--                      requiresAmmo : true if weapon attacks require ammunition (NPC basic attacks use 0 ammo)
--                      damageScope  : damageBonus scope ("bareHand", "firearms", "wands")
--                      damage       : base damage points of a basic attack (tunable default)
--                      damageType   : DamageTypes id of basic attacks ("Physical" for Spiky claws, "Mental" for
--                                     Mindkicker's head kick — Classes.txt mentions Mindkicker's mental head kick)
--   abilities      : map { [abilityId] = level } of learned abilities with their exact starting levels
--                    (keys of data/Abilities.lua, level >= 1, at least one ability; never level 0)
--   prefab         : prefab asset path spawned for this NPC type. How to provide the path:
--                    * Preferred: project-relative path to the source prefab as shown in the Asset
--                      Browser / Explorer from the project root, for example
--                      "Prefabs/npcs/NPC_Spiky.prefab". Case does not matter and both "/" and "\"
--                      are accepted. The file must be saved in the project and processed by
--                      Asset Processor so its ".spawnable" product exists.
--                    * Alternative: the compiled product path relative to Cache/pc, for example
--                      "prefabs/npcs/npc_spiky.spawnable" (the assetHint shown in Inspector).
--                    Runtime normalization: backslashes become "/", the path is lowercased and a
--                    trailing ".prefab" is replaced by ".spawnable" before GameDirector asks
--                    AssetCatalogRequestBus for the AssetId. Both forms above resolve to the same
--                    prefab. The prefab hierarchy must be ContainerEntity -> root child holding
--                    NpcController -> Model (see Prefabs/npcs/NPC_Spiky.prefab).
--                    If this field is "" (empty), or the path cannot be resolved in the catalog,
--                    GameDirector logs one warning and falls back to its legacy SpikyPrefab /
--                    MindkickerPrefab properties.
--   aggroRange     : hex distance within which the NPC considers the player for offensive abilities (tunable)
--   preferredRange : hex distance the NPC tries to keep from the player when repositioning (tunable default)

local NpcTypes = {
    List = { "spiky", "mindkicker", "mech_golem" }, -- Ordered list of all NPC type ids for deterministic iteration

    spiky = { -- Spiky: close-quarters melee attacker that causes bleeding with its spines
        id = "spiky",
        name = "Spiky",
        description = "Melee monster covered in sharp spines; strikes with spiky slashes that cause bleeding.",
        startingLevel = 1, -- Starts at level 1 (tunable default)
        xpReward = 25, -- XP granted to the player on kill (tunable default)
        baseAttributes = { -- Four base attributes (tunable defaults; lowercase keys)
            strength = 6,
            dexterity = 5,
            intelligence = 4,
            constitution = 3,
        },
        weapon = { -- Claws/spines melee profile (tunable defaults)
            icon = "",
            family = "spines",
            minRange = 1,
            maxRange = 1,
            requiresAmmo = false,
            damageScope = "bareHand",
            damage = 10,
            damageType = "Physical",
        },
        abilities = { -- Exact ability levels this type owns (Player and NPCs.txt)
            bayonet = 1, -- Close-quarter piercing strike (100% weapon damage + bleeding)
        },
        prefab = "Prefabs/npcs/NPC_Spiky.prefab", -- Source prefab path (see field docs at the top)
        aggroRange = 8, -- Considers offensive abilities within 8 tiles (tunable default)
        preferredRange = 1, -- Wants to stand adjacent to the player (tunable default)
    },

    mindkicker = { -- Mindkicker: psychic harasser that blinds, paralyzes and kicks minds
        id = "mindkicker",
        name = "Mindkicker",
        description = "Psychic attacker that disrupts the mind (blind, paralysis) and kicks with Mental damage.",
        startingLevel = 2, -- Slightly tougher than Spiky (tunable default)
        xpReward = 40, -- XP granted to the player on kill (tunable default)
        baseAttributes = { -- Four base attributes (tunable defaults; lowercase keys)
            strength = 4,
            dexterity = 6,
            intelligence = 8,
            constitution = 2,
        },
        weapon = { -- Head kick: melee Mental attack referenced by Balanced mind in Classes.txt
            icon = "",
            family = "bareHand",
            minRange = 1,
            maxRange = 1,
            requiresAmmo = false,
            damageScope = "bareHand",
            damage = 8,
            damageType = "Mental",
        },
        abilities = { -- Exact ability levels this type owns; classId stays nil (classless NPC)
            paralize = 1, -- Mind lock: target can't act (Classes.txt mental theme)            
        },
        prefab = "Prefabs/npcs/NPC_Mindkicker.prefab", -- Source prefab path (see field docs at the top)
        aggroRange = 8, -- Considers offensive abilities within 8 tiles (tunable default)
        preferredRange = 2, -- Likes to hover 2 tiles away when not closing for a head kick (tunable default)
    },
    
    mech_golem = { -- Spiky: close-quarters melee attacker that causes bleeding with its spines
        id = "mech_golem",
        name = "Mechanical golem",
        description = "A huge mechanical construct.",
        startingLevel = 1, -- Starts at level 1 (tunable default)
        xpReward = 25, -- XP granted to the player on kill (tunable default)
        baseAttributes = { -- Four base attributes (tunable defaults; lowercase keys)
            strength = 6,
            dexterity = 4,
            intelligence = 2,
            constitution = 8,
        },
        weapon = { -- Claws/spines melee profile (tunable defaults)
            icon = "",
            family = "bareHand",
            minRange = 1,
            maxRange = 1,
            requiresAmmo = false,
            damageScope = "bareHand",
            damage = 10,
            damageType = "Physical",
        },
        abilities = { -- Exact ability levels this type owns (Player and NPCs.txt)
            
        },
        prefab = "Prefabs/npcs/NPC_Golem.prefab", -- Source prefab path (see field docs at the top)
        aggroRange = 8, -- Considers offensive abilities within 8 tiles (tunable default)
        preferredRange = 1, -- Wants to stand adjacent to the player (tunable default)
    },
}

return NpcTypes
