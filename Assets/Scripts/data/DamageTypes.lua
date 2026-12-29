-- Canonical damage type identifiers (Damage types.txt).
-- Read-only constants; do not write to this table at runtime.
-- "Mental" and "Meditative" are not listed in Damage types.txt but are required by
-- Classes.txt (Balanced mind and Iron skin resist mental; Meditative punch deals meditative damage).
local DamageTypes = {
    List = { -- Ordered array of all damage type ids (use ipairs, never pairs, to iterate)
        "Physical",   -- Physical: non-magical weapon, bullet and melee damage
        "Fire",       -- Fire: burning / incendiary damage (rifle incendiary ammo, Fireball)
        "Ice",        -- Ice: cold / frost damage (ice bullets)
        "Lightning",  -- Lightning: electrical damage
        "Magic",      -- Magic: arcane spell damage
        "Divine",     -- Divine: holy / sacred damage
        "Nil",        -- Nil: void / non-elemental magic damage listed in Damage types.txt
        "Poison",     -- Poison: venom damage and poison status sources
        "Acid",       -- Acid: corrosive damage (acid flasks)
        "Mental",     -- Mental: psychic / mental attacks from Classes.txt (e.g. Mindkicker's head kick)
        "Meditative", -- Meditative: monk channeled inner energy damage from Classes.txt
    },
}

return DamageTypes
