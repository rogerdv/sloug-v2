-- Shared map configuration: the single source for every map value.
-- Read-only constants; do not write to this table at runtime.
local MapConfig = {
    -- Layout (flat-top hexagonal tiles in a rectangular grid, no rotation needed)
    TILE_SIZE = 0.4,      -- distance from a tile center to its corners, in meters
    HEIGHT_STEP = 0.075,  -- Z offset per elevation level (hill ring = 1, hill center = 2)
    TILE_TOP = 0.025,     -- height of the tile top face above its pivot
    TILE_YAW = 0.0,       -- tile rotation around Z, in degrees

    -- Generation
    -- 30 columns by 26 rows cover a square area (about 18 x 18 m)
    MAP_WIDTH = 30,       -- columns (X)
    MAP_HEIGHT = 26,      -- rows (Y)
    MAP_SEED = 12345,     -- same seed, same map

    WATER_REGIONS = 7,
    WATER_MIN_RADIUS = 1,
    WATER_MAX_RADIUS = 3,

    HILL_REGIONS = 10,    -- each hill is a raised tile plus its six neighbors
    HILL_MIN_RADIUS = 1,
    HILL_MAX_RADIUS = 2,

    EDGE_FILL_CHANCE = 0.6, -- chance to keep each outer-ring tile of a region of water (irregular shores)

    DECORATION_CHANCE = 0.15, -- chance for a land tile to receive a decoration

    EXIT_MIN = 1,         -- access points to other maps (at most one per side, max 4)
    EXIT_MAX = 3,
}

return MapConfig
