-- Shared map configuration: the single source for every map value.
-- Read-only constants; do not write to this table at runtime.
local MapConfig = {
    -- Layout (flat-top hexagonal tiles in a rectangular grid, no rotation needed)
    TILE_SIZE = 0.4,      -- distance from a tile center to its corners, in meters
    HEIGHT_STEP = 0.075,  -- Z offset per elevation level (hill ring = 1, hill center = 2)
    TILE_TOP = 0.025,     -- height of the tile top face above its pivot
    TILE_YAW = 0.0,       -- tile rotation around Z, in degrees

    -- Generation    
    MAP_WIDTH = 50,       -- columns (X)
    MAP_HEIGHT = 50,      -- rows (Y)
    MAP_SEED = 12345,     -- world seed, one per game: every map derives from it

    WATER_REGIONS = 5,
    WATER_MIN_RADIUS = 1,
    WATER_MAX_RADIUS = 2,

    HILL_REGIONS = 10,    -- each hill is a raised tile plus its six neighbors

    EDGE_FILL_CHANCE = 0.6, -- chance to keep each outer-ring tile of a region of water (irregular shores)


    DOWN_EXIT_CHANCE = 0.5, -- chance for a map to have a way down inside it
    DECORATION_CHANCE = 0.1, -- chance for a land tile to receive a decoration
}

return MapConfig
