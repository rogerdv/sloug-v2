-- Coordinates for hexagonal tiles arranged in a rectangular grid.
-- Odd-q offset layout: each column is a vertical stack of flat-top hexagons,
-- and odd columns are shifted half a tile up (+Y) so every tile has six neighbors.
-- Pure math helpers: no O3DE API calls, loadable in a standalone Lua interpreter.
local GridCoordinates = {}

local SQRT3 = math.sqrt(3.0)

--- Rounds to the nearest integer, including negative values.
-- @param value number: value to round
-- @return number: nearest integer
local function round(value)
    if value >= 0 then
        return math.floor(value + 0.5)
    end
    return math.ceil(value - 0.5)
end

--- Converts offset grid coordinates into axial hex coordinates.
-- Odd-q offset with odd columns shifted +Y: q = col, r = row - floor(col / 2).
-- @param col number: grid column
-- @param row number: grid row
-- @return number, number: axial q and r
local function toAxial(col, row)
    return col, row - math.floor(col / 2)
end

--- World position of a tile center.
-- The origin (col = 0, row = 0, elevation = 0) is at (0, 0, 0).
-- @param col number: grid column
-- @param row number: grid row
-- @param elevation number: elevation level
-- @param tileSize number: distance from a tile center to its corners, in meters
-- @param heightStep number: Z offset per elevation level
-- @return number, number, number: world x, y, z
function GridCoordinates.ToWorld(col, row, elevation, tileSize, heightStep)
    local x = tileSize * 1.5 * col
    local y = tileSize * SQRT3 * (row + 0.5 * (col % 2))
    local z = elevation * heightStep
    return x, y, z
end

--- Converts a world position to the nearest grid cell.
-- @param x number: world X
-- @param y number: world Y
-- @param z number: world Z
-- @param tileSize number: distance from a tile center to its corners, in meters
-- @param heightStep number: Z offset per elevation level (optional)
-- @return table: { col, row, elevation }
function GridCoordinates.FromWorld(x, y, z, tileSize, heightStep)
    if not tileSize or tileSize <= 0 then
        return nil
    end

    local col = round(x / (tileSize * 1.5))
    local row = round(y / (tileSize * SQRT3) - 0.5 * (col % 2))

    local elevation = 0
    if heightStep and heightStep > 0 then
        elevation = round(z / heightStep)
    end

    return { col = col, row = row, elevation = elevation }
end

--- Hex-grid distance in tiles between two offset coordinates.
-- @param col1 number, row1 number: first cell
-- @param col2 number, row2 number: second cell
-- @return number: distance in tiles
function GridCoordinates.Distance(col1, row1, col2, row2)
    local q1, r1 = toAxial(col1, row1)
    local q2, r2 = toAxial(col2, row2)
    local dq, dr = q1 - q2, r1 - r2
    return math.max(math.abs(dq), math.abs(dr), math.abs(dq + dr))
end

return GridCoordinates
