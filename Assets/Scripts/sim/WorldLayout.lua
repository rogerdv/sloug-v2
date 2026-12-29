-- How the maps of one game connect to each other. The world is an endless grid
-- of maps addressed by (mapX, mapY); east is +X and north is +Y. Everything is
-- derived from the world seed (MapConfig.MAP_SEED), so a map and its exits are
-- the same every time they are visited, without storing them.
--
-- Exits belong to the edge shared by two maps, so both sides agree on them.
-- Each map opens either its north or its east edge. Therefore every map has one
-- to three exits (at most one per side) and all maps are connected.
--
-- Pure module: no O3DE API calls and no mutable module-level state.

local Rng = require("Assets.Scripts.sim.Rng")

local WorldLayout = {}

-- Side indices, in the order of RectMapGenerator.SIDE_NAMES.
local NORTH, EAST, SOUTH, WEST = 1, 2, 3, 4

-- Salts that keep the values derived from the same coordinates independent.
local SALT_MAP, SALT_CHOICE, SALT_NORTH_EDGE, SALT_EAST_EDGE = 1, 2, 3, 4

--- Seed of the terrain and decorations of one map.
-- @param worldSeed number: seed of the game
-- @param mapX number: map column in the world
-- @param mapY number: map row in the world
-- @return number
function WorldLayout.MapSeed(worldSeed, mapX, mapY)
    return Rng.Hash(worldSeed, mapX, mapY, SALT_MAP)
end

--- Whether a map opens its north edge; otherwise it opens its east edge.
-- @param worldSeed number: seed of the game
-- @param mapX number: map column in the world
-- @param mapY number: map row in the world
-- @return boolean
local function opensNorth(worldSeed, mapX, mapY)
    return Rng.New(Rng.Hash(worldSeed, mapX, mapY, SALT_CHOICE)):Chance(0.5)
end

--- Position of the exit along an edge, never on a corner.
-- @param worldSeed number: seed of the game
-- @param mapX number: column of the map that owns the edge
-- @param mapY number: row of the map that owns the edge
-- @param salt number: SALT_NORTH_EDGE or SALT_EAST_EDGE
-- @param min number: first column or row of the map
-- @param max number: last column or row of the map
-- @return number: column (north edge) or row (east edge)
local function edgePosition(worldSeed, mapX, mapY, salt, min, max)
    return Rng.New(Rng.Hash(worldSeed, mapX, mapY, salt)):Int(min + 1, max - 1)
end

--- Exits of one map, ordered by side.
-- @param worldSeed number: seed of the game
-- @param mapX number: map column in the world
-- @param mapY number: map row in the world
-- @param bounds table: { minCol, maxCol, minRow, maxRow } (a generated map works)
-- @return table: array of { col, row, side }
function WorldLayout.Exits(worldSeed, mapX, mapY, bounds)
    local exits = {}

    --- Appends one exit.
    -- @param col number: border column
    -- @param row number: border row
    -- @param side number: side index
    local function add(col, row, side)
        table.insert(exits, { col = col, row = row, side = side })
    end

    if opensNorth(worldSeed, mapX, mapY) then
        add(edgePosition(worldSeed, mapX, mapY, SALT_NORTH_EDGE, bounds.minCol, bounds.maxCol),
            bounds.maxRow, NORTH)
    else
        add(bounds.maxCol,
            edgePosition(worldSeed, mapX, mapY, SALT_EAST_EDGE, bounds.minRow, bounds.maxRow), EAST)
    end
    -- The south and west edges belong to the neighbors on those sides.
    if opensNorth(worldSeed, mapX, mapY - 1) then
        add(edgePosition(worldSeed, mapX, mapY - 1, SALT_NORTH_EDGE, bounds.minCol, bounds.maxCol),
            bounds.minRow, SOUTH)
    end
    if not opensNorth(worldSeed, mapX - 1, mapY) then
        add(bounds.minCol,
            edgePosition(worldSeed, mapX - 1, mapY, SALT_EAST_EDGE, bounds.minRow, bounds.maxRow), WEST)
    end
    return exits
end

return WorldLayout
