-- Pure procedural generator for a rectangular map of hexagonal tiles in odd-q
-- offset coordinates. No O3DE calls, so it can run in a standalone Lua interpreter.
--
-- Result of Generate():
--   map.width, map.height : map size in columns and rows
--   map.minCol, map.maxCol: column bounds (0,0 is the map center)
--   map.minRow, map.maxRow: row bounds
--   map.x, map.y          : position of the map in the world (see sim/WorldLayout.lua)
--   map.depth             : 1 for the initial layer, increasing downwards
--   map.seed              : seed of this map, derived from the world seed
--   map.cells             : cells indexed by "col:row"
--   map.cellOrder         : cells as an array, in a stable order (use it to iterate)
--   map.exits             : access points to other maps
-- Cell:
--   col, row              : offset coordinates
--   terrain               : "ground" | "water"
--   elevation             : 0 flat, 1 next to a hill center, 2 hill center
--   walkable              : true if the tile can be reached from the map center
--   decoration            : decoration id or nil
--   exit                  : exit table or nil
--   neighbors             : adjacent cells inside the map
--   spawnTickets          : filled by the spawner component, used for cleanup
-- Exit:
--   col, row              : cell of the exit (border, or inside for "down"/"up")
--   side                  : side index 1..6 (see SIDE_NAMES)

local Rng = require("Assets.Scripts.sim.Rng")
local GridCoordinates = require("Assets.Scripts.Utils.GridCoordinates")
local WorldLayout = require("Assets.Scripts.sim.WorldLayout")

local RectMapGenerator = {}

-- Neighbor offsets of a flat-top hexagon in odd-q coordinates, for even and odd columns.
local EVEN_NEIGHBORS = { { 0, -1 }, { 0, 1 }, { -1, -1 }, { -1, 0 }, { 1, -1 }, { 1, 0 } }
local ODD_NEIGHBORS = { { 0, -1 }, { 0, 1 }, { -1, 0 }, { -1, 1 }, { 1, 0 }, { 1, 1 } }

-- Exit directions: map sides clockwise from north (+Y), then the two inner ones.
RectMapGenerator.SIDE_NAMES = { "north", "east", "south", "west", "down", "up" }

--- Key of a cell inside map.cells.
-- @param col number: grid column
-- @param row number: grid row
-- @return string
function RectMapGenerator.Key(col, row)
    return string.format("%d:%d", col, row)
end

--- Cell lookup.
-- @param map table: generated map
-- @param col number: grid column
-- @param row number: grid row
-- @return table|nil: the cell, or nil when outside the map
function RectMapGenerator.GetCell(map, col, row)
    return map.cells[RectMapGenerator.Key(col, row)]
end

--- Tile distance between two grid positions.
-- @param col1 number, row1 number: first position
-- @param col2 number, row2 number: second position
-- @return number: distance in tiles
function RectMapGenerator.Distance(col1, row1, col2, row2)
    return GridCoordinates.Distance(col1, row1, col2, row2)
end

--- World position of the map reached through an exit.
-- @param map table: origin map
-- @param exit table: exit taken (side)
-- @return number, number: map column and row in the world
function RectMapGenerator.NeighborMap(map, exit)
    local side = RectMapGenerator.SIDE_NAMES[exit.side]
    if side == "north" then
        return map.x, map.y + 1
    elseif side == "south" then
        return map.x, map.y - 1
    elseif side == "east" then
        return map.x + 1, map.y
    elseif side == "down" then
        return map.x, map.y + WorldLayout.LAYER_STRIDE
    elseif side == "up" then
        return map.x, map.y - WorldLayout.LAYER_STRIDE
    end
    return map.x - 1, map.y
end

--- Grid position where a traveller appears in the destination map. Border exits
-- lead to the opposite border; "down" and "up" keep the same tile.
-- The tile may not be walkable there; see HexMovement.FindStartCell.
-- @param map table: destination map
-- @param exit table: exit taken in the origin map (col, row, side)
-- @return number, number: column and row
function RectMapGenerator.ArrivalPosition(map, exit)
    local side = RectMapGenerator.SIDE_NAMES[exit.side]
    if side == "north" then
        return exit.col, map.minRow
    elseif side == "south" then
        return exit.col, map.maxRow
    elseif side == "east" then
        return map.minCol, exit.row
    elseif side == "down" or side == "up" then
        return exit.col, exit.row
    end
    return map.maxCol, exit.row
end

--- Creates a rectangular map made only of walkable ground, centered on (0, 0).
-- @param width number: amount of columns
-- @param height number: amount of rows
-- @param seed number: map seed
-- @return table: the map
local function createEmptyMap(width, height, seed)
    local minCol = -math.floor(width / 2)
    local maxCol = minCol + width - 1
    local minRow = -math.floor(height / 2)
    local maxRow = minRow + height - 1

    local map = {
        width = width,
        height = height,
        minCol = minCol,
        maxCol = maxCol,
        minRow = minRow,
        maxRow = maxRow,
        seed = seed,
        cells = {},
        cellOrder = {},
        exits = {},
    }

    for col = minCol, maxCol do
        for row = minRow, maxRow do
            local cell = { col = col, row = row, terrain = "ground", elevation = 0, walkable = true }
            map.cells[RectMapGenerator.Key(col, row)] = cell
            table.insert(map.cellOrder, cell)
        end
    end

    -- Neighbors are resolved once: the flood fill runs many times per map.
    for _, cell in ipairs(map.cellOrder) do
        cell.neighbors = {}
        local offsets = (cell.col % 2 == 0) and EVEN_NEIGHBORS or ODD_NEIGHBORS
        for _, offset in ipairs(offsets) do
            local neighbor = RectMapGenerator.GetCell(map, cell.col + offset[1], cell.row + offset[2])
            if neighbor then
                table.insert(cell.neighbors, neighbor)
            end
        end
    end
    return map
end

--- Picks centers for circular regions that neither touch each other nor the map center.
-- The one-tile gap keeps regions from merging into bigger ones.
-- @param map table: map being generated
-- @param rng table: random stream
-- @param regions table: regions already placed (new ones are appended)
-- @param kind string: "water" or "hill"
-- @param count number: regions wanted (fewer if there is no room)
-- @param minRadius number: smallest region radius
-- @param maxRadius number: largest region radius
local function placeRegions(map, rng, regions, kind, count, minRadius, maxRadius)
    local placed = 0
    for _ = 1, count * 30 do
        if placed >= count then
            return
        end
        local center = map.cellOrder[rng:Int(1, #map.cellOrder)]
        local radius = rng:Int(minRadius, maxRadius)
        -- The starting tile (0, 0) and its neighbors stay flat ground.
        local free = RectMapGenerator.Distance(center.col, center.row, 0, 0) > radius + 1
        for _, other in ipairs(regions) do
            if RectMapGenerator.Distance(center.col, center.row, other.col, other.row)
                <= radius + other.radius + 1 then
                free = false
                break
            end
        end
        if free then
            table.insert(regions, { kind = kind, col = center.col, row = center.row, radius = radius })
            placed = placed + 1
        end
    end
end

--- Writes the terrain of each region into the cells.
-- @param map table: map being generated
-- @param rng table: random stream
-- @param regions table: regions to paint
-- @param edgeChance number: chance to keep each tile of a water region's outer ring
local function paintRegions(map, rng, regions, edgeChance)
    for _, region in ipairs(regions) do
        for _, cell in ipairs(map.cellOrder) do
            local distance = RectMapGenerator.Distance(cell.col, cell.row, region.col, region.row)
            if distance <= region.radius then
                if region.kind == "hill" then
                    -- Full height at the center, half on the adjacent tiles.
                    cell.elevation = distance == 0 and 2 or 1
                elseif distance < region.radius or rng:Chance(edgeChance) then
                    cell.terrain = "water"
                    cell.walkable = false
                end
            end
        end
    end
end

--- Flood fill over walkable cells starting at the map center.
-- @param map table: map being generated
-- @return table: set of reached cells (cell -> true)
-- @return number: amount of reached cells
local function findReachable(map)
    local start = RectMapGenerator.GetCell(map, 0, 0)
    local reached = { [start] = true }
    local queue = { start }
    local head = 1
    while head <= #queue do
        local cell = queue[head]
        head = head + 1
        for _, nextCell in ipairs(cell.neighbors) do
            if nextCell.walkable and not reached[nextCell]
                and math.abs(nextCell.elevation - cell.elevation) <= 1 then
                reached[nextCell] = true
                table.insert(queue, nextCell)
            end
        end
    end
    return reached, #queue
end

--- Marks as not walkable the land that water has cut off from the center.
-- @param map table: map being generated
local function closeUnreachable(map)
    local reached = findReachable(map)
    for _, cell in ipairs(map.cellOrder) do
        if not reached[cell] then
            cell.walkable = false
        end
    end
end

--- Turns water into ground along a shortest path from a cell to the map center.
-- @param map table: map being generated
-- @param cell table: cell that must become reachable
local function carvePath(map, cell)
    while cell do
        if cell.terrain == "water" then
            cell.terrain = "ground"
            cell.walkable = true
        end
        local nextCell = nil
        local best = RectMapGenerator.Distance(cell.col, cell.row, 0, 0)
        for _, neighbor in ipairs(cell.neighbors) do
            local distance = RectMapGenerator.Distance(neighbor.col, neighbor.row, 0, 0)
            if distance < best then
                nextCell, best = neighbor, distance
            end
        end
        cell = nextCell
    end
end

--- Creates the access points dictated by the world layout. Their position is
-- shared with the neighbor map, so the terrain adapts to them.
-- @param map table: map being generated
-- @param worldSeed number: seed of the game
-- @param downChance number: probability that a map has a way down
local function placeExits(map, worldSeed, downChance)
    for _, exit in ipairs(WorldLayout.Exits(worldSeed, map.x, map.y, map, downChance)) do
        local cell = RectMapGenerator.GetCell(map, exit.col, exit.row)
        if not findReachable(map)[cell] then
            carvePath(map, cell)
        end
        cell.exit = exit
        table.insert(map.exits, exit)
    end
end

--- Picks one decoration according to the weights.
-- @param rng table: random stream
-- @param decorations table: array of { id, weight, blocks }
-- @return table: the chosen entry
local function pickDecoration(rng, decorations)
    local total = 0
    for _, entry in ipairs(decorations) do
        total = total + entry.weight
    end
    local roll = rng:Next() * total
    for _, entry in ipairs(decorations) do
        roll = roll - entry.weight
        if roll < 0 then
            return entry
        end
    end
    return decorations[#decorations]
end

--- Scatters decorations over reachable land. A blocking decoration is discarded
-- if it would leave any walkable tile (or exit) unreachable.
-- @param map table: map being generated
-- @param rng table: random stream
-- @param decorations table: array of { id, weight, blocks }
-- @param chance number: chance per tile
local function placeDecorations(map, rng, decorations, chance)
    if #decorations == 0 then
        return
    end
    local _, walkableCount = findReachable(map)
    for _, cell in ipairs(map.cellOrder) do
        local isStart = cell.col == 0 and cell.row == 0
        if cell.walkable and not cell.exit and not isStart and rng:Chance(chance) then
            local entry = pickDecoration(rng, decorations)
            if not entry.blocks then
                cell.decoration = entry.id
            else
                cell.walkable = false
                local _, reachedCount = findReachable(map)
                if reachedCount == walkableCount - 1 then
                    cell.decoration = entry.id
                    walkableCount = reachedCount
                else
                    cell.walkable = true
                end
            end
        end
    end
end

--- Generates a complete rectangular map.
-- @param config table: values with the field names of Globals/MapConfig.lua
-- @param decorations table: array of { id, weight, blocks }
-- @param mapX number|nil: map column in the world, 0 when omitted
-- @param mapY number|nil: packed map row (includes the depth), 0 when omitted
-- @return table: the map (see the header of this file)
function RectMapGenerator.Generate(config, decorations, mapX, mapY)
    local x, y = mapX or 0, mapY or 0
    local mapSeed = WorldLayout.MapSeed(config.MAP_SEED, x, y)
    local rng = Rng.New(mapSeed)
    local map = createEmptyMap(config.MAP_WIDTH, config.MAP_HEIGHT, mapSeed)
    map.x, map.y = x, y
    map.depth = WorldLayout.Depth(y)

    local regions = {}
    placeRegions(map, rng, regions, "water", config.WATER_REGIONS,
        config.WATER_MIN_RADIUS, config.WATER_MAX_RADIUS)
    placeRegions(map, rng, regions, "hill", config.HILL_REGIONS,
        1, 1)
    paintRegions(map, rng, regions, config.EDGE_FILL_CHANCE)

    placeExits(map, config.MAP_SEED, config.DOWN_EXIT_CHANCE)
    closeUnreachable(map)
    placeDecorations(map, rng, decorations, config.DECORATION_CHANCE)

    return map
end

return RectMapGenerator
