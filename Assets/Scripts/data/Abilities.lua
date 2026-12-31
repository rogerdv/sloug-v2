-- Ability definitions (Ability system.txt and Classes.txt).
-- Keyed by ability id for O(1) lookup; iterate a class's abilities through Classes (ordered array).
-- Read-only constants: do not write to these tables at runtime.
-- AbilitySystem.lua evaluates these definitions at any ability level (supports levels above 150).
--
-- Ability definition members (present on every entry):
--   id               : unique string id, equal to the key in this table
--   name             : display name taken from Classes.txt
--   icon             : UI icon asset path relative to the project root. An empty string means unassigned.
--   kind             : "passive" (always active once learned), "sustained" (toggled on and paid per turn,
--                      e.g. a magic barrier) or "active" (cast/used on a target or location)
--   description      : short rule text from the design documents
--   targetType       : target selector: "self" (caster itself / self-centered), "target" (a unit/actor)
--                      or "location" (a hex tile location)
--   minRange         : minimum distance in hex tiles to a valid target (0 for self or weapon range)
--   maxRange         : maximum distance in hex tiles to a valid target (0 for self or weapon range;
--                      on non-self abilities, 0 means "use equipped weapon range")
--   radius           : base area-of-effect radius in tiles around the target point at level 1 (0 = no area)
--   radiusStepLevels : ability levels per +1 tile of radius (0 = fixed radius; 5 = +1 tile every 5 levels,
--                      computed as radius + floor(level / radiusStepLevels))
--   energyCost       : energy points spent when activating or toggling on (0 for passives / free actions)
--   energyUpkeep     : energy points spent per turn to maintain a sustained ability (0 otherwise)
--   ammoCost         : ammunition units spent when used (0 when no ammo is consumed)
--   consumesTurn     : true if using/activating it consumes the character's turn (Game design and loop.txt)
--   effects          : ordered array of effect tables (all effects apply together when executed)
--
-- Effect tables share scaling fields:
--   scaleMode : "percent" -> base * (1 + perLevel/100 * (level - 1))   (linear % of base per level, default rule)
--               "flat"    -> base + perLevel * (level - 1)              (linear units per level)
--               "none"    -> base                                       (does not change with level)
--               At level 0 (locked/unlearned) computed magnitudes are 0. Percentages are not capped at 100
--               except failChance, which is clamped to [0, 100].
-- Effect types and their specific fields:
--   "damage"     : type, damageType ("weapon" = inherit equipped weapon/ammo damage types, otherwise a
--                  DamageTypes id), unit ("percent" = % of weapon damage, "flat" = base damage points),
--                  base, scaleMode, perLevel, failChanceBase (fail % before level reduction),
--                  failChancePerLevel (percentage points subtracted per level: fail% = clamp(base - perLevel*level, 0, 100))
--   "status"     : type, status ("bleeding", "blind", "paralyzed"), base (duration in turns at level 1),
--                  damagePerTurn (HP lost per turn at level 1, 0 if non-damaging), scaleMode, perLevel.
--                  Status rules (Classes.txt / Game design and loop.txt): blind targets cannot attack (can still move);
--                  paralyzed targets cannot act (lose their turns: no move, attack or ability); bleeding loses HP per turn.
--   "armorBonus" : type, armorTypes (armor categories boosted: "cuirass", "clothes", "leather", "mail", "plate"),
--                  base (% bonus to armor protection at level 1), scaleMode, perLevel
--   "resistance" : type, damageTypes (DamageTypes ids whose resistance increases), base (% resistance at level 1),
--                  scaleMode, perLevel
--   "damageBonus": type, scope ("all", "firearms", "wands", "bareHand"), base (% damage bonus at level 1), scaleMode, perLevel
--   "barrier"    : type, base (absorb shield points at level 1 for sustained magic barriers), scaleMode, perLevel
--
-- Note: where the documents give no numeric base (e.g. damage, energy, protection %), tunable proposed
-- defaults are provided and marked "(tunable default)". Explicit document numbers are kept exact.

local Abilities = {
    -- ===================== Soldier abilities =====================
    bayonet = { -- Ability definition for Bayonet
        id = "bayonet", -- Unique ability id
        name = "Bayonet", -- Display name from Classes.txt
        icon = "",
        kind = "active", -- Close-quarter attack action
        description = "Close quarter range attack, causes bleeding.", -- Classes.txt text
        targetType = "target", -- Targets a single adjacent unit
        minRange = 1, -- Close quarter: adjacent tiles only
        maxRange = 1, -- Close quarter: maximum 1 tile
        radius = 0, -- Single target, no splash
        radiusStepLevels = 0, -- Radius is fixed
        energyCost = 0, -- Physical attack costs no energy (tunable default)
        energyUpkeep = 0, -- Not sustained
        ammoCost = 0, -- Bayonet blade does not fire a bullet
        consumesTurn = true, -- Attacking consumes one turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "damage", -- Direct damage effect
                damageType = "Physical", -- Blade damage type
                unit = "percent", -- Expressed as percentage of equipped weapon damage
                base = 100, -- 100% weapon damage at level 1 (tunable default)
                scaleMode = "percent", -- Linear percent improvement of base per level
                perLevel = 3, -- +3% of base per level above 1 (tunable default)
                failChanceBase = 0, -- Never fails due to skill formula (tunable default)
                failChancePerLevel = 0, -- No per-level fail reduction needed
            },
            {
                type = "status", -- Applies a status condition
                status = "bleeding", -- Bleeding status (causes HP loss over time)
                base = 3, -- Bleeding duration in turns at level 1 (tunable default)
                damagePerTurn = 5, -- HP lost per turn at level 1 (tunable default)
                scaleMode = "percent", -- Scales duration and damagePerTurn by percent of base
                perLevel = 3, -- +3% of base per level above 1 (tunable default)
            },
        },
    },

    burst = { -- Ability definition for Burst
        id = "burst", -- Unique ability id
        name = "Burst", -- Display name from Classes.txt
        icon = "",
        kind = "active", -- Fires a burst of 3 bullets
        description = "Fires 3 bullets at same time, each one causing less damage. Bullets 2 and 3 have 30%-skill level and 40%-skill level chance to fail (1% less per level).", -- Classes.txt rule
        targetType = "target", -- Targets an enemy unit
        minRange = 0, -- 0 on non-self = weapon minimum range
        maxRange = 0, -- 0 on non-self = equipped rifle maximum range
        radius = 0, -- Bullets hit the single target
        radiusStepLevels = 0, -- Radius is fixed
        energyCost = 0, -- Firing bullets costs ammo instead of energy
        energyUpkeep = 0, -- Not sustained
        ammoCost = 3, -- Fires 3 bullets, consumes 3 ammo units (tunable default)
        consumesTurn = true, -- Firing consumes one turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            -- Bullet 1: never fails; deals less than a normal single shot.
            {
                type = "damage", -- Damage effect for bullet 1
                damageType = "weapon", -- Inherits equipped ammo damage types (fire, ice, normal...)
                unit = "percent", -- Percentage of rifle damage
                base = 60, -- 60% of rifle damage per bullet (tunable default for "less damage")
                scaleMode = "percent", -- Linear percent growth per level
                perLevel = 3, -- +3% of base per level (tunable default)
                failChanceBase = 0, -- Bullet 1 never fails (Classes.txt only limits bullets 2 and 3)
                failChancePerLevel = 0, -- Fail chance stays 0
            },
            -- Bullet 2: fail chance = max(0, 30 - level)% -> "30% - skill level".
            {
                type = "damage", -- Damage effect for bullet 2
                damageType = "weapon", -- Inherits equipped ammo damage types
                unit = "percent", -- Percentage of rifle damage
                base = 60, -- Same reduced per-bullet damage as bullet 1 (tunable default)
                scaleMode = "percent", -- Linear percent growth per level
                perLevel = 3, -- +3% of base per level (tunable default)
                failChanceBase = 30, -- Formula 30% - level% (clamped at 0%) gives 29% at level 1
                failChancePerLevel = 1, -- Each skill level reduces fail chance by 1 percentage point
            },
            -- Bullet 3: fail chance = max(0, 40 - level)% -> "40% - skill level".
            {
                type = "damage", -- Damage effect for bullet 3
                damageType = "weapon", -- Inherits equipped ammo damage types
                unit = "percent", -- Percentage of rifle damage
                base = 60, -- Same reduced per-bullet damage (tunable default)
                scaleMode = "percent", -- Linear percent growth per level
                perLevel = 3, -- +3% of base per level (tunable default)
                failChanceBase = 40, -- Formula 40% - level% (clamped at 0%) gives 39% at level 1
                failChancePerLevel = 1, -- Each skill level reduces fail chance by 1 percentage point
            },
        },
    },

    headshot = { -- Ability definition for Headshot
        id = "headshot", -- Unique ability id
        name = "Headshot", -- Display name from Classes.txt
        icon = "",
        kind = "active", -- Precision rifle shot
        description = "Causes 2x damage.", -- Classes.txt text
        targetType = "target", -- Targets an enemy unit
        minRange = 0, -- Uses weapon minimum range
        maxRange = 0, -- Uses equipped rifle maximum range
        radius = 0, -- Single target shot
        radiusStepLevels = 0, -- Radius is fixed
        energyCost = 0, -- Costs ammo, not energy
        energyUpkeep = 0, -- Not sustained
        ammoCost = 1, -- Fires one rifle bullet (tunable default)
        consumesTurn = true, -- Attacking consumes one turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "damage", -- Direct weapon damage
                damageType = "weapon", -- Inherits equipped ammo damage types
                unit = "percent", -- Percentage of weapon damage
                base = 200, -- 200% = 2x weapon damage at level 1 (exact from Classes.txt)
                scaleMode = "percent", -- Linear percent improvement per level (Ability system.txt)
                perLevel = 2, -- +2% of base per level above 1 (tunable default)
                failChanceBase = 0, -- No extra skill failure chance specified
                failChancePerLevel = 0, -- Fail reduction unused
            },
        },
    },

    heavy_armor = { -- Ability definition for Heavy armor
        id = "heavy_armor", -- Unique ability id
        name = "Heavy armor", -- Display name from Classes.txt
        icon = "",
        kind = "passive", -- Passive armor training
        description = "Improves protection provided by cuirasses.", -- Classes.txt text
        targetType = "self", -- Applies to the character itself
        minRange = 0, -- Not a targeted ability
        maxRange = 0, -- Not a targeted ability
        radius = 0, -- No area
        radiusStepLevels = 0, -- Fixed
        energyCost = 0, -- Passive has no activation cost
        energyUpkeep = 0, -- Passive needs no upkeep
        ammoCost = 0, -- Passive uses no ammo
        consumesTurn = false, -- Passive effects never cost a turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "armorBonus", -- Improves protection of worn armor pieces
                armorTypes = { "cuirass", "mail", "plate" }, -- Classes.txt: cuirasses; Item system.txt groups Heavy armor as mail and plates
                base = 15, -- +15% armor protection at level 1 (tunable default)
                scaleMode = "percent", -- Linear percent improvement per level
                perLevel = 3, -- +3% of base per level above 1 (tunable default)
            },
        },
    },

    firearms = { -- Ability definition for Firearms
        id = "firearms", -- Unique ability id
        name = "Firearms", -- Display name from Classes.txt
        icon = "",
        kind = "passive", -- Weapon proficiency passive
        description = "Improves damage caused by firearms.", -- Classes.txt text
        targetType = "self", -- Applies to the character itself
        minRange = 0, -- Not a targeted ability
        maxRange = 0, -- Not a targeted ability
        radius = 0, -- No area
        radiusStepLevels = 0, -- Fixed
        energyCost = 0, -- Passive has no cost
        energyUpkeep = 0, -- Passive has no upkeep
        ammoCost = 0, -- Passive uses no ammo
        consumesTurn = false, -- Passive never consumes a turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "damageBonus", -- Percentage bonus to damage dealt
                scope = "firearms", -- Applies to firearms damage only
                base = 10, -- +10% firearm damage at level 1 (tunable default)
                scaleMode = "percent", -- Linear percent improvement of base per level
                perLevel = 3, -- +3% of base per level above 1 (tunable default)
            },
        },
    },

    -- ===================== Mage abilities =====================
    fireball = { -- Ability definition for Fireball
        id = "fireball", -- Unique ability id
        name = "Fireball", -- Display name from Classes.txt
        icon = "",
        kind = "active", -- Casted offensive spell
        description = "Casts a fireball that explodes on a location, dealing Fire damage (numbers tunable in data).", -- Name in Classes.txt; numeric details proposed
        targetType = "location", -- Cast on a hex tile location (Ability system.txt: target or location)
        minRange = 1, -- Minimum cast distance in tiles (tunable default)
        maxRange = 5, -- Maximum cast distance in tiles (tunable default)
        radius = 1, -- Explosion radius in tiles around target hex (tunable default)
        radiusStepLevels = 0, -- Explosion radius fixed unless configured
        energyCost = 6, -- Energy cost to cast (tunable default; Energy = Int * 3 in Player and NPCs.txt)
        energyUpkeep = 0, -- Not sustained
        ammoCost = 0, -- Spell needs no ammo
        consumesTurn = true, -- Casting a spell consumes a turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "damage", -- Direct spell damage
                damageType = "Fire", -- Fire damage type
                unit = "flat", -- Flat base damage points (combat adds spell damage bonus from Intelligence)
                base = 18, -- 18 base Fire damage at level 1 (tunable default)
                scaleMode = "percent", -- Improves by a little percent per level (Ability system.txt)
                perLevel = 3, -- +3% of base per level above 1 (tunable default)
                failChanceBase = 0, -- No skill-level misfire specified
                failChancePerLevel = 0, -- Misfire reduction unused
            },
        },
    },

    arcane_shield = { -- Ability definition for Arcane shield
        id = "arcane_shield", -- Unique ability id
        name = "Arcane shield", -- Display name from Classes.txt
        icon = "",
        kind = "sustained", -- Sustained magic barrier (Ability system.txt example of sustained)
        description = "Maintains a magic barrier around the caster that absorbs damage while energy upkeep is paid (numbers tunable in data).", -- Proposed behavior from name and sustained example
        targetType = "self", -- Barrier surrounds the caster
        minRange = 0, -- Centered on self
        maxRange = 0, -- Centered on self
        radius = 0, -- Protects only the caster
        radiusStepLevels = 0, -- Fixed
        energyCost = 4, -- Energy to raise the barrier (tunable default)
        energyUpkeep = 2, -- Energy per turn to sustain the barrier (tunable default)
        ammoCost = 0, -- Uses no ammo
        consumesTurn = true, -- Toggling/activating costs one turn (tunable default)
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "barrier", -- Absorb shield protecting the caster while sustained
                base = 30, -- Absorbs 30 damage at level 1 (tunable default)
                scaleMode = "percent", -- Improves by a little percent per level
                perLevel = 3, -- +3% of base per level above 1 (tunable default)
            },
        },
    },

    red_ring_of_death = { -- Ability definition for Red ring of death
        id = "red_ring_of_death", -- Unique ability id
        name = "Red ring of death", -- Display name from Classes.txt
        icon = "",
        kind = "active", -- Instant area spell (type not stated in doc; active proposed)
        description = "Unleashes a ring of destructive fire on a target location (type, range, radius and damage are tunable proposals; doc only names it).", -- Classes.txt only gives the name
        targetType = "location", -- Cast on a target hex location (tunable choice)
        minRange = 1, -- Minimum cast distance in tiles (tunable default)
        maxRange = 5, -- Maximum cast distance in tiles (tunable default)
        radius = 2, -- Ring/area radius in tiles (tunable default)
        radiusStepLevels = 0, -- Radius fixed unless configured
        energyCost = 14, -- High energy cost for a heavy AoE spell (tunable default)
        energyUpkeep = 0, -- Active spell, no upkeep
        ammoCost = 0, -- Uses no ammo
        consumesTurn = true, -- Casting consumes one turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "damage", -- Area damage effect
                damageType = "Fire", -- Fire damage (red ring of fire theme; tunable)
                unit = "flat", -- Flat base damage points
                base = 30, -- 30 base Fire damage at level 1 (tunable default)
                scaleMode = "percent", -- Improves by a little percent per level
                perLevel = 3, -- +3% of base per level above 1 (tunable default)
                failChanceBase = 0, -- No misfire specified
                failChancePerLevel = 0, -- Misfire reduction unused
            },
        },
    },

    light_armor = { -- Ability definition for Light armor
        id = "light_armor", -- Unique ability id (shared by Mage, Monk, Priest, Illusionist)
        name = "Light armor", -- Display name from Classes.txt
        icon = "",
        kind = "passive", -- Armor training passive
        description = "Improves protection provided by clothes and leather armor.", -- Classes.txt text
        targetType = "self", -- Applies to the character itself
        minRange = 0, -- Not targeted
        maxRange = 0, -- Not targeted
        radius = 0, -- No area
        radiusStepLevels = 0, -- Fixed
        energyCost = 0, -- Passive cost
        energyUpkeep = 0, -- Passive upkeep
        ammoCost = 0, -- No ammo
        consumesTurn = false, -- Passive never uses a turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "armorBonus", -- Improves worn armor protection
                armorTypes = { "clothes", "leather" }, -- Armor categories boosted (Classes.txt / Item system.txt)
                base = 15, -- +15% protection bonus at level 1 (tunable default)
                scaleMode = "percent", -- Linear percent improvement per level
                perLevel = 3, -- +3% of base per level above 1 (tunable default)
            },
        },
    },

    wands = { -- Ability definition for Wands
        id = "wands", -- Unique ability id (shared by Mage, Priest, Illusionist)
        name = "Wands", -- Display name from Classes.txt
        icon = "",
        kind = "passive", -- Weapon proficiency passive
        description = "Improves damage caused by wands.", -- Classes.txt text
        targetType = "self", -- Applies to self
        minRange = 0, -- Not targeted
        maxRange = 0, -- Not targeted
        radius = 0, -- No area
        radiusStepLevels = 0, -- Fixed
        energyCost = 0, -- Passive cost
        energyUpkeep = 0, -- Passive upkeep
        ammoCost = 0, -- No ammo
        consumesTurn = false, -- Passive never uses a turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "damageBonus", -- Damage percentage bonus
                scope = "wands", -- Applies to wand damage only
                base = 10, -- +10% wand damage at level 1 (tunable default)
                scaleMode = "percent", -- Linear percent improvement per level
                perLevel = 3, -- +3% of base per level above 1 (tunable default)
            },
        },
    },

    -- ===================== Monk abilities =====================
    meditative_punch = { -- Ability definition for Meditative punch
        id = "meditative_punch", -- Unique ability id
        name = "Meditative punch", -- Display name from Classes.txt
        icon = "",
        kind = "active", -- Melee strike ability
        description = "The monk channels his meditation through the fist, inflicting meditative damage.", -- Classes.txt text
        targetType = "target", -- Single adjacent enemy
        minRange = 1, -- Melee punch range: adjacent tile
        maxRange = 1, -- Melee punch range: 1 tile
        radius = 0, -- Single target
        radiusStepLevels = 0, -- Fixed
        energyCost = 3, -- Energy channeled into the strike (tunable default)
        energyUpkeep = 0, -- Not sustained
        ammoCost = 0, -- Bare fist uses no ammo
        consumesTurn = true, -- Attacking consumes one turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "damage", -- Direct strike damage
                damageType = "Meditative", -- Meditative damage type (from Classes.txt)
                unit = "flat", -- Flat base damage points (combat adds melee/attribute bonuses)
                base = 15, -- 15 base Meditative damage at level 1 (tunable default)
                scaleMode = "percent", -- Linear percent growth per level
                perLevel = 3, -- +3% of base per level above 1 (tunable default)
                failChanceBase = 0, -- No skill misfire specified
                failChancePerLevel = 0, -- Misfire reduction unused
            },
        },
    },

    energetic_aura = { -- Ability definition for Energetic aura
        id = "energetic_aura", -- Unique ability id
        name = "Energetic aura", -- Display name from Classes.txt
        icon = "",
        kind = "sustained", -- Aura maintained around the monk (sustained fits "aura emits energy"; tunable)
        description = "The monk emits energy damaging all surrounding enemies, 1 tile radius, increases 1 tile every 5 levels.", -- Classes.txt text
        targetType = "self", -- Aura is centered on the monk
        minRange = 0, -- Self-centered
        maxRange = 0, -- Affected tiles are determined by radius, not cast range
        radius = 1, -- Base radius: 1 tile (exact from Classes.txt)
        radiusStepLevels = 5, -- Increases +1 tile every 5 levels (Classes.txt): radius + floor(level/5)
        energyCost = 3, -- Energy to emit/activate the aura (tunable default)
        energyUpkeep = 2, -- Energy per turn to maintain the aura (tunable default)
        ammoCost = 0, -- Uses no ammo
        consumesTurn = true, -- Toggling on costs a turn (tunable default)
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "damage", -- Damages all enemies inside radius each turn while sustained
                damageType = "Magic", -- Energy damage mapped to Magic (tunable; could be Meditative)
                unit = "flat", -- Flat base damage points per pulse/turn
                base = 8, -- 8 energy damage at level 1 (tunable default)
                scaleMode = "percent", -- Linear percent growth per level
                perLevel = 3, -- +3% of base per level above 1 (tunable default)
                failChanceBase = 0, -- Aura pulses do not misfire
                failChancePerLevel = 0, -- Misfire reduction unused
            },
        },
    },

    project_energy = { -- Ability definition for Project energy
        id = "project_energy", -- Unique ability id
        name = "Project energy", -- Display name from Classes.txt
        icon = "",
        kind = "active", -- Ranged energy strike
        description = "Projects energy, striking enemies beyond melee range (2 tiles).", -- Classes.txt text
        targetType = "target", -- Targets a single enemy beyond melee range
        minRange = 2, -- Beyond melee (melee is 1 tile): minimum 2 tiles
        maxRange = 2, -- Reaches 2 tiles away (Classes.txt: "(2 tiles)")
        radius = 0, -- Single target strike
        radiusStepLevels = 0, -- Fixed
        energyCost = 5, -- Energy to project the blast (tunable default)
        energyUpkeep = 0, -- Not sustained
        ammoCost = 0, -- Uses no ammo
        consumesTurn = true, -- Ability consumes a turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "damage", -- Direct energy damage
                damageType = "Magic", -- Energy damage mapped to Magic (tunable; could be Meditative)
                unit = "flat", -- Flat base damage points
                base = 20, -- 20 base damage at level 1 (tunable default)
                scaleMode = "percent", -- Linear percent growth per level
                perLevel = 3, -- +3% of base per level above 1 (tunable default)
                failChanceBase = 0, -- No skill misfire specified
                failChancePerLevel = 0, -- Misfire reduction unused
            },
        },
    },

    iron_skin = { -- Ability definition for Iron skin
        id = "iron_skin", -- Unique ability id
        name = "Iron skin", -- Display name from Classes.txt
        icon = "",
        kind = "passive", -- Explicitly passive in Classes.txt
        description = "Increases all damage resistances, except mental.", -- Classes.txt text
        targetType = "self", -- Applies to self
        minRange = 0, -- Not targeted
        maxRange = 0, -- Not targeted
        radius = 0, -- No area
        radiusStepLevels = 0, -- Fixed
        energyCost = 0, -- Passive cost
        energyUpkeep = 0, -- Passive upkeep
        ammoCost = 0, -- No ammo
        consumesTurn = false, -- Passive never consumes a turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "resistance", -- Damage resistance bonus
                -- All damage types except "Mental" (Damage types.txt types + Meditative, excluding Mental)
                damageTypes = { "Physical", "Fire", "Ice", "Lightning", "Magic", "Divine", "Nil", "Poison", "Acid", "Meditative" }, -- DamageTypes ids covered by this resistance bonus
                base = 8, -- +8% resistance to each listed type at level 1 (tunable default)
                scaleMode = "percent", -- Linear percent improvement per level
                perLevel = 2, -- +2% of base per level above 1 (tunable default)
            },
        },
    },

    balanced_mind = { -- Ability definition for Balanced mind
        id = "balanced_mind", -- Unique ability id
        name = "Balanced mind", -- Display name from Classes.txt
        icon = "",
        kind = "passive", -- Ongoing mental resistance passive
        description = "Resist mental attacks (like head kick from Mindkicker).", -- Classes.txt text
        targetType = "self", -- Applies to self
        minRange = 0, -- Not targeted
        maxRange = 0, -- Not targeted
        radius = 0, -- No area
        radiusStepLevels = 0, -- Fixed
        energyCost = 0, -- Passive cost
        energyUpkeep = 0, -- Passive upkeep
        ammoCost = 0, -- No ammo
        consumesTurn = false, -- Passive never consumes a turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "resistance", -- Mental resistance bonus
                damageTypes = { "Mental" }, -- Only mental damage is resisted by this ability
                base = 15, -- +15% mental resistance at level 1 (tunable default)
                scaleMode = "percent", -- Linear percent improvement per level
                perLevel = 3, -- +3% of base per level above 1 (tunable default)
            },
        },
    },

    close_quarter_combat = { -- Ability definition for Close Quarter Combat
        id = "close_quarter_combat", -- Unique ability id
        name = "Close Quarter Combat", -- Display name from Classes.txt
        icon = "",
        kind = "passive", -- Unarmed proficiency passive
        description = "Improves bare hand damage.", -- Classes.txt text
        targetType = "self", -- Applies to self
        minRange = 0, -- Not targeted
        maxRange = 0, -- Not targeted
        radius = 0, -- No area
        radiusStepLevels = 0, -- Fixed
        energyCost = 0, -- Passive cost
        energyUpkeep = 0, -- Passive upkeep
        ammoCost = 0, -- No ammo
        consumesTurn = false, -- Passive never consumes a turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "damageBonus", -- Damage percentage bonus
                scope = "bareHand", -- Applies to bare-hand damage
                base = 10, -- +10% bare-hand damage at level 1 (tunable default)
                scaleMode = "percent", -- Linear percent improvement per level
                perLevel = 3, -- +3% of base per level above 1 (tunable default)
            },
        },
    },

    -- ===================== Priest abilities =====================
    versatile_blessing = { -- Ability definition for Versatile blessing
        id = "versatile_blessing", -- Unique ability id
        name = "Versatile blessing", -- Display name from Classes.txt
        icon = "",
        kind = "passive", -- Explicitly passive in Classes.txt
        description = "Increases damage resistances.", -- Classes.txt text
        targetType = "self", -- Applies to self
        minRange = 0, -- Not targeted
        maxRange = 0, -- Not targeted
        radius = 0, -- No area
        radiusStepLevels = 0, -- Fixed
        energyCost = 0, -- Passive cost
        energyUpkeep = 0, -- Passive upkeep
        ammoCost = 0, -- No ammo
        consumesTurn = false, -- Passive never consumes a turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "resistance", -- Broad resistance bonus (unlike Iron skin, doc states no exception)
                damageTypes = { "Physical", "Fire", "Ice", "Lightning", "Magic", "Divine", "Nil", "Poison", "Acid", "Mental", "Meditative" }, -- DamageTypes ids covered by this resistance bonus
                base = 6, -- +6% to all resistances at level 1 (tunable default)
                scaleMode = "percent", -- Linear percent improvement per level
                perLevel = 2, -- +2% of base per level above 1 (tunable default)
            },
        },
    },

    hammer_of_god = { -- Ability definition for Hammer of God
        id = "hammer_of_god", -- Unique ability id
        name = "Hammer of God", -- Display name from Classes.txt
        icon = "",
        kind = "passive", -- Explicitly passive in Classes.txt
        description = "You are the hammer of God, doesn't matter which one. Increases damage 5% per level.", -- Classes.txt text
        targetType = "self", -- Applies to self
        minRange = 0, -- Not targeted
        maxRange = 0, -- Not targeted
        radius = 0, -- No area
        radiusStepLevels = 0, -- Fixed
        energyCost = 0, -- Passive cost
        energyUpkeep = 0, -- Passive upkeep
        ammoCost = 0, -- No ammo
        consumesTurn = false, -- Passive never consumes a turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "damageBonus", -- Damage percentage bonus
                scope = "all", -- Boosts all damage types/sources of the character
                base = 5, -- +5% damage at level 1 (5% per level: base + perLevel*(level-1) = 5*level%)
                scaleMode = "flat", -- Linear 5 percentage points per level (5%, 10%, 15%...)
                perLevel = 5, -- +5 percentage points per level above 1 (exact 5% per level rule)
            },
        },
    },

    -- ===================== Illusionist abilities =====================
    magic_arrow = { -- Ability definition for Magic arrow
        id = "magic_arrow", -- Unique ability id
        name = "Magic arrow", -- Display name from Classes.txt
        icon = "",
        kind = "active", -- Offensive spell cast on a target
        description = "Causes normal damage, increases damage with level, range: 3 tiles.", -- Classes.txt text
        targetType = "target", -- Single enemy target
        minRange = 1, -- Minimum range 1 tile
        maxRange = 3, -- Range 3 tiles (exact from Classes.txt)
        radius = 0, -- Single target projectile
        radiusStepLevels = 0, -- Fixed
        energyCost = 4, -- Energy to cast (tunable default)
        energyUpkeep = 0, -- Not sustained
        ammoCost = 0, -- Magical arrow, does not consume physical bow ammo
        consumesTurn = true, -- Casting consumes a turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "damage", -- Direct damage (no status rider)
                damageType = "Physical", -- Doc says "normal damage" -> mapped to Physical (change to "Magic" if intended)
                unit = "flat", -- Flat base damage points
                base = 16, -- 16 base damage at level 1 (tunable default)
                scaleMode = "percent", -- "increases damage with level"
                perLevel = 3, -- +3% of base per level above 1 (tunable default)
                failChanceBase = 0, -- No skill misfire specified
                failChancePerLevel = 0, -- Misfire reduction unused
            },
        },
    },

    color_explosion = { -- Ability definition for Color explosion
        id = "color_explosion", -- Unique ability id
        name = "Color explosion", -- Display name from Classes.txt
        icon = "",
        kind = "active", -- Crowd-control spell
        description = "Blinds target for 2 turns. Blind targets can't attack.", -- Classes.txt text
        targetType = "target", -- Single target unit
        minRange = 1, -- Minimum cast range (tunable default)
        maxRange = 3, -- Maximum cast range in tiles (tunable default)
        radius = 0, -- Single target ("Blinds target")
        radiusStepLevels = 0, -- Fixed
        energyCost = 8, -- Energy to cast (tunable default)
        energyUpkeep = 0, -- Not sustained
        ammoCost = 0, -- Uses no ammo
        consumesTurn = true, -- Casting consumes a turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "status", -- Applies a status condition
                status = "blind", -- Blind: target cannot attack (but can still move)
                base = 2, -- 2 turns duration at level 1 (exact from Classes.txt)
                damagePerTurn = 0, -- Blind deals no direct HP damage per turn
                scaleMode = "percent", -- Duration improves slowly by percent per level (Ability system.txt)
                perLevel = 2, -- +2% of base turns per level (rounded to whole turns in AbilitySystem)
            },
        },
    },

    paralize = { -- Ability definition for Paralize
        id = "paralize", -- Unique ability id (id follows Classes.txt spelling "Paralize")
        name = "Paralize", -- Display name from Classes.txt
        icon = "",
        kind = "active", -- Hard crowd-control spell
        description = "Target can't act for 3 turns.", -- Classes.txt text
        targetType = "target", -- Single target unit
        minRange = 1, -- Minimum cast range (tunable default)
        maxRange = 3, -- Maximum cast range in tiles (tunable default)
        radius = 0, -- Single target
        radiusStepLevels = 0, -- Fixed
        energyCost = 12, -- Higher energy cost for stronger lockdown (tunable default)
        energyUpkeep = 0, -- Not sustained
        ammoCost = 0, -- Uses no ammo
        consumesTurn = true, -- Casting consumes a turn
        effects = { -- Ordered array of effects applied when the ability is used (see effect members below)
            {
                type = "status", -- Applies a status condition
                status = "paralyzed", -- Paralyzed: target cannot act (loses its turns for the duration)
                base = 3, -- 3 turns duration at level 1 (exact from Classes.txt)
                damagePerTurn = 0, -- Paralyze deals no direct HP damage per turn
                scaleMode = "percent", -- Duration improves slowly by percent per level (Ability system.txt)
                perLevel = 2, -- +2% of base turns per level (rounded to whole turns in AbilitySystem)
            },
        },
    },
}

return Abilities
