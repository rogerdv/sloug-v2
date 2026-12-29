-- Decorations that can appear on land tiles.
--   id     : key used by the spawner to choose the prefab
--   weight : relative frequency
--   blocks : true if the tile stops being walkable
local Decorations = {
    { id = "tree",  weight = 5, blocks = true },
    { id = "rock",  weight = 2, blocks = true },
    { id = "grass", weight = 4, blocks = false },
}

return Decorations
