-- How the maps of one game connect to each other. The world is a stack of
-- layers, each an endless grid of maps; east is +X and north is +Y. Depth 1 is
-- the layer of the initial map and its border neighbors; an exit inside a map
-- leads down to the map at the same grid position one layer below.
--
-- A map is addressed by two numbers (mapX, mapY), which is what the ScriptEvents
-- carry. The depth is packed into mapY: mapY = gridY + (depth - 1) * LAYER_STRIDE,
-- so depth 1 has mapY == gridY. Use Depth() and GridY() to unpack it. Everything is
-- derived from the world seed (MapConfig.MAP_SEED), so a map and its exits are
-- the same every time they are visited, without storing them.
--
-- Exits belong to the edge shared by two maps, so both sides agree on them.
-- Each map opens either its north or its east edge. Therefore every map has one
-- to three border exits (at most one per side) and each layer is connected.
-- Going down arrives on an "up" exit at the same tile, which leads back.
--
-- Pure module: no O3DE API calls and no mutable module-level state.

local Rng = require("Assets.Scripts.sim.Rng")

local WorldLayout = {}

-- Side indices, in the order of RectMapGenerator.SIDE_NAMES.
local NORTH, EAST, SOUTH, WEST, DOWN, UP = 1, 2, 3, 4, 5, 6

-- mapY distance between two layers (grid rows range over -500000..499999).
WorldLayout.LAYER_STRIDE = 1000000

-- Salts that keep the values derived from the same coordinates independent.
local SALT_MAP, SALT_CHOICE, SALT_NORTH_EDGE, SALT_EAST_EDGE, SALT_DOWN = 1, 2, 3, 4, 5

--- Depth of a map.
-- @param mapY number: packed map row
-- @return number: 1 for the initial layer, increasing downwards
function WorldLayout.Depth(mapY)
    return math.floor((mapY + WorldLayout.LAYER_STRIDE // 2) / WorldLayout.LAYER_STRIDE) + 1
end

--- Row of a map inside its layer.
-- @param mapY number: packed map row
-- @return number
function WorldLayout.GridY(mapY)
    return mapY - (WorldLayout.Depth(mapY) - 1) * WorldLayout.LAYER_STRIDE
end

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

--- Tile of the exit that leads from a map to the one below. Odd depths use the
-- west half and even depths the east half, so it never overlaps the "up" exit of
-- the same map. It keeps away from the borders and from the map center.
-- @param worldSeed number: seed of the game
-- @param mapX number: map column in the world
-- @param mapY number: packed map row of the upper map
-- @param bounds table: { minCol, maxCol, minRow, maxRow }
-- @param chance number: probability that a map has a way down
-- @return number|nil, number|nil: column and row, or nil when there is none
local function downPosition(worldSeed, mapX, mapY, bounds, chance)
    local rng = Rng.New(Rng.Hash(worldSeed, mapX, mapY, SALT_DOWN))
    if not rng:Chance(chance) then
        return nil
    end
    local col
    if WorldLayout.Depth(mapY) % 2 == 1 then
        col = rng:Int(bounds.minCol + 3, -3)
    else
        col = rng:Int(3, bounds.maxCol - 3)
    end
    return col, rng:Int(bounds.minRow + 3, bounds.maxRow - 3)
end

--- Exits of one map, ordered by side.
-- @param worldSeed number: seed of the game
-- @param mapX number: map column in the world
-- @param mapY number: map row in the world
-- @param bounds table: { minCol, maxCol, minRow, maxRow } (a generated map works)
-- @param downChance number: probability that a map has a way down
-- @return table: array of { col, row, side }
function WorldLayout.Exits(worldSeed, mapX, mapY, bounds, downChance)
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

    local downCol, downRow = downPosition(worldSeed, mapX, mapY, bounds, downChance)
    if downCol then
        add(downCol, downRow, DOWN)
    end
    -- The way up is the way down of the map above.
    if WorldLayout.Depth(mapY) > 1 then
        local upCol, upRow = downPosition(worldSeed, mapX, mapY - WorldLayout.LAYER_STRIDE,
            bounds, downChance)
        if upCol then
            add(upCol, upRow, UP)
        end
    end
    return exits
end

return WorldLayout
