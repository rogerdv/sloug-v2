-- Pure movement rules for hexagonal maps in odd-q offset coordinates, plus
-- left-stick direction handling (sectors, settle delay, hysteresis and latch).
-- Pure module: no O3DE API calls and no mutable module-level state.

local GridCoordinates = require("Assets.Scripts.Utils.GridCoordinates")
local RectMapGenerator = require("Assets.Scripts.sim.RectMapGenerator")

local HexMovement = {}

local SQRT3 = math.sqrt(3.0)

-- Neighbor offsets (dCol, dRow) by direction name for odd-q flat-top hexagons.
-- Even columns use EVEN_OFFSETS, odd columns (shifted +0.5 in Y) use ODD_OFFSETS.
local EVEN_OFFSETS = {
    North = { 0, 1 },
    South = { 0, -1 },
    NWest = { -1, 0 },
    SWest = { -1, -1 },
    NEast = { 1, 0 },
    SEast = { 1, -1 },
}

local ODD_OFFSETS = {
    North = { 0, 1 },
    South = { 0, -1 },
    NWest = { -1, 1 },
    SWest = { -1, 0 },
    NEast = { 1, 1 },
    SEast = { 1, 0 },
}

-- World angles (degrees, counter-clockwise from +X) of the six neighbor centers.
local DIRECTION_CENTER_DEG = {
    NEast = 30.0,
    North = 90.0,
    NWest = 150.0,
    SWest = 210.0,
    South = 270.0,
    SEast = 330.0,
}

--- Arc tangent of two arguments compatible with Lua 5.1 and later versions.
-- @param y number: numerator (vertical component)
-- @param x number: denominator (horizontal component)
-- @return number: angle in radians in [-pi, pi]
local function atan2(y, x)
    if math.atan2 ~= nil then
        return math.atan2(y, x)
    end
    return math.atan(y, x)
end

--- Grid offset of a named direction for a given column parity.
-- @param directionName string: direction id ("North", "South", "NWest", "SWest", "NEast", "SEast")
-- @param col number: column index whose parity selects the offset table
-- @return number|nil, number|nil: dCol and dRow, or nil when the direction is unknown
function HexMovement.Offset(directionName, col)
    local offsets = (col % 2 == 0) and EVEN_OFFSETS or ODD_OFFSETS
    local offset = offsets[directionName]
    if offset == nil then
        return nil, nil
    end
    return offset[1], offset[2]
end

--- Offset coordinates of the adjacent hexagon in a direction, without checking the map.
-- @param col number: origin column
-- @param row number: origin row
-- @param directionName string: direction id
-- @return number|nil, number|nil: target column and row, or nil when unknown
function HexMovement.GetNeighbor(col, row, directionName)
    local dCol, dRow = HexMovement.Offset(directionName, col)
    if dCol == nil then
        return nil, nil
    end
    return col + dCol, row + dRow
end

--- Validates a step to an adjacent hexagon.
-- A step is valid only when the origin and destination cells exist, the destination
-- is hex-grid distance 1 away, is walkable, and differs in elevation by at most 1.
-- @param map table: generated map (with map.cells)
-- @param col number: current column
-- @param row number: current row
-- @param directionName string: direction id
-- @return table|nil: destination cell table, or nil if the step is not allowed
function HexMovement.ValidateStep(map, col, row, directionName)
    if map == nil or map.cells == nil then
        return nil
    end

    local fromCell = RectMapGenerator.GetCell(map, col, row)
    if fromCell == nil then
        return nil
    end

    local targetCol, targetRow = HexMovement.GetNeighbor(col, row, directionName)
    if targetCol == nil then
        return nil
    end

    local cell = RectMapGenerator.GetCell(map, targetCol, targetRow)
    if cell == nil or cell.walkable ~= true then
        return nil
    end
    if GridCoordinates.Distance(col, row, cell.col, cell.row) ~= 1 then
        return nil
    end
    if math.abs(cell.elevation - fromCell.elevation) > 1 then
        return nil
    end

    return cell
end

--- Finds the initial walkable cell for a desired grid position.
-- Uses (col, row) when walkable; otherwise the nearest walkable cell in stable
-- cellOrder order; otherwise (0, 0) as a last resort.
-- @param map table: generated map
-- @param col number: desired column
-- @param row number: desired row
-- @return table|nil: chosen cell table, or nil if the map has no cells
function HexMovement.FindStartCell(map, col, row)
    if map == nil or map.cells == nil then
        return nil
    end

    local startCol = col or 0
    local startRow = row or 0
    local preferred = RectMapGenerator.GetCell(map, startCol, startRow)
    if preferred ~= nil and preferred.walkable == true then
        return preferred
    end

    local best = nil
    local bestDistance = nil
    for _, cell in ipairs(map.cellOrder or {}) do
        if cell.walkable == true then
            local distance = GridCoordinates.Distance(startCol, startRow, cell.col, cell.row)
            if bestDistance == nil or distance < bestDistance then
                best = cell
                bestDistance = distance
            end
        end
    end
    if best ~= nil then
        return best
    end

    return RectMapGenerator.GetCell(map, 0, 0)
end

--- Radial magnitude of a 2D stick vector.
-- @param x number: horizontal axis value
-- @param y number: vertical axis value
-- @return number: sqrt(x^2 + y^2)
function HexMovement.Magnitude(x, y)
    return math.sqrt(x * x + y * y)
end

--- Returns whether the stick position lies inside the radial dead zone.
-- @param x number: horizontal axis value
-- @param y number: vertical axis value
-- @param deadZone number: radial dead zone threshold
-- @return boolean: true when the stick is inside the dead zone
function HexMovement.IsInDeadZone(x, y, deadZone)
    return HexMovement.Magnitude(x, y) < (deadZone or 0.0)
end

--- Maps a stick vector to the nearest 60-degree neighbor sector.
-- Sectors are bounded at 0, 60, 120, 180, 240 and 300 degrees because the hex
-- neighbors sit at 30, 90, 150, 210, 270 and 330 degrees (+Y is 90 degrees).
-- @param x number: horizontal stick value (positive = +X)
-- @param y number: vertical stick value (positive = +Y)
-- @return string|nil: direction name, or nil when both axes are zero
function HexMovement.DirectionFromJoystick(x, y)
    if x == 0.0 and y == 0.0 then
        return nil
    end

    local ax = math.abs(x)
    local ay = math.abs(y)

    if y >= 0.0 then
        if ay >= SQRT3 * ax then
            return "North"
        end
        if x >= 0.0 then
            return "NEast"
        end
        return "NWest"
    end

    if ay >= SQRT3 * ax then
        return "South"
    end
    if x >= 0.0 then
        return "SEast"
    end
    return "SWest"
end

--- Angle of a stick vector in degrees in [0, 360), counter-clockwise from +X.
-- @param x number: horizontal stick value
-- @param y number: vertical stick value
-- @return number: angle in degrees
function HexMovement.AngleFromJoystick(x, y)
    local angle = atan2(y, x) * 180.0 / math.pi
    if angle < 0.0 then
        angle = angle + 360.0
    end
    return angle
end

--- Checks whether an angle sits far enough from sector boundaries.
-- Without a reference direction (initial sector), only the 30-degree half-sector
-- applies. When changing sectors, an extra hysteresis margin is required so stick
-- noise around a boundary does not flip the pending direction.
-- @param angle number: angle in degrees in [0, 360)
-- @param name string: candidate direction name
-- @param referenceName string|nil: previous pending direction, if any
-- @param hysteresisDeg number: angular margin in degrees for sector changes
-- @return boolean: true when the angle is stable inside the candidate sector
local function isDirectionStable(angle, name, referenceName, hysteresisDeg)
    local center = DIRECTION_CENTER_DEG[name]
    if center == nil then
        return false
    end

    local diff = math.abs(angle - center)
    if diff > 180.0 then
        diff = 360.0 - diff
    end

    local margin = 0.0
    if referenceName ~= nil and referenceName ~= name then
        margin = hysteresisDeg or 0.0
    end

    return diff <= (30.0 - margin)
end

--- Creates a fresh left-stick state table (one per controller instance).
-- @return table: state with latched, pending and activeTime fields
function HexMovement.CreateJoystickState()
    return {
        latched = false,
        pending = nil,
        activeTime = 0.0,
    }
end

--- Advances the pure left-stick state machine by one step.
-- Returns a new state table (never mutates state or config) and the direction to
-- step on the exact tick a push is confirmed. Once it fires, latched stays true
-- (one step per push, even if the stick changes sector) until the stick returns
-- inside the dead zone, which re-arms the latch.
-- @param state table: previous state from CreateJoystickState or UpdateJoystick
-- @param x number: current horizontal stick value
-- @param y number: current vertical stick value
-- @param dt number: elapsed time in seconds
-- @param config table: { deadZone number, settleDelay number, hysteresisDeg number }
-- @return table, string|nil: new state table and direction name to step (or nil)
function HexMovement.UpdateJoystick(state, x, y, dt, config)
    local nextState = {
        latched = state.latched or false,
        pending = state.pending,
        activeTime = state.activeTime or 0.0,
    }

    local deadZone = (config and config.deadZone) or 0.35
    local settleDelay = (config and config.settleDelay) or 0.0
    local hysteresisDeg = (config and config.hysteresisDeg) or 0.0

    if HexMovement.IsInDeadZone(x, y, deadZone) then
        nextState.latched = false
        nextState.pending = nil
        nextState.activeTime = 0.0
        return nextState, nil
    end

    if nextState.latched then
        return nextState, nil
    end

    local name = HexMovement.DirectionFromJoystick(x, y)
    if name == nil then
        return nextState, nil
    end
    local angle = HexMovement.AngleFromJoystick(x, y)

    if nextState.pending == nil then
        if not isDirectionStable(angle, name, nil, hysteresisDeg) then
            nextState.activeTime = 0.0
            return nextState, nil
        end
        nextState.pending = name
        nextState.activeTime = dt or 0.0
    elseif name ~= nextState.pending then
        if not isDirectionStable(angle, name, nextState.pending, hysteresisDeg) then
            -- Noise near a sector boundary: keep the pending direction and its timer.
            return nextState, nil
        end
        nextState.pending = name
        nextState.activeTime = dt or 0.0
    else
        nextState.activeTime = nextState.activeTime + (dt or 0.0)
    end

    if nextState.activeTime < settleDelay then
        return nextState, nil
    end

    nextState.latched = true
    return nextState, nextState.pending
end

return HexMovement
