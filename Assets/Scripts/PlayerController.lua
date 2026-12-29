-- Player movement controller for the hexagonal map.
-- The player walks one adjacent tile per command; new commands are not accepted
-- until the current step has finished.
--
-- Input events (defined in PlayerInput.inputbindings):
--   Q = NWest, W = North, E = NEast, A = SWest, S = South, D = SEast.
--   Gamepad left stick (JoystickX / JoystickY): one step per push; the stick
--   must return to the center before it can trigger another step.
--
-- Enter / gamepad A (EnterMap, defined in GameInput.inputbindings) travels to the
-- neighbor map while the player stands idle on an exit tile.
--
-- The movement rules (neighbors, walkability, elevation) and the stick state
-- machine live in the pure module sim/HexMovement.lua.

local MapConfig = require("Assets.Scripts.Globals.MapConfig")
local Decorations = require("Assets.Scripts.data.Decorations")
local RectMapGenerator = require("Assets.Scripts.sim.RectMapGenerator")
local GridCoordinates = require("Assets.Scripts.Utils.GridCoordinates")
local HexMovement = require("Assets.Scripts.sim.HexMovement")

local PlayerController = {
    Properties = {
        MapEventsAsset = {
            default = ScriptEventsAssetRef(),
            description = "MapEvents.scriptevents, used to ask the map spawner to load another map",
        },
        ModelEntity = {
            default = EntityId(),
            description = "Child entity with Actor and AnimGraph components where the Move parameter is set",
        },
        StepDuration = {
            default = 0.6,
            description = "Seconds needed to walk from one tile to the adjacent one",
        },
        ModelYawOffset = {
            default = 0.0,
            description = "Extra rotation in degrees around Z to align the model forward with local +Y",
        },
        JoystickDeadZone = {
            default = 0.35,
            description = "Radial dead zone of the left stick; returning inside it re-arms the stick",
        },
        JoystickSettleDelay = {
            default = 0.06,
            description = "Seconds a left-stick direction must remain stable before it triggers a step",
        },
        JoystickHysteresisDeg = {
            default = 14.0,
            description = "Angular margin in degrees required to switch to another stick sector while settling",
        },
    }
}

-- Keyboard event names; each one is also the direction id used by HexMovement.
local DIRECTION_EVENTS = { "NWest", "North", "NEast", "SWest", "South", "SEast" }

-- Left-stick event names and the instance field that caches each axis.
local AXIS_EVENTS = {
    JoystickX = "stickX",
    JoystickY = "stickY",
}

-- Boolean parameter of MageAnim.animgraph that switches between idle and walk.
local MOVE_PARAMETER = "Move"

--- Arc tangent of two arguments, compatible with Lua 5.1 and later versions.
-- @param y number: numerator
-- @param x number: denominator
-- @return number: angle in radians in [-pi, pi]
local function atan2(y, x)
    if math.atan2 ~= nil then
        return math.atan2(y, x)
    end
    return math.atan(y, x)
end

--- World position where the player stands on a cell.
-- @param cell table: map cell with col, row and elevation
-- @return number, number, number: world x, y, z on the top face of the tile
local function standingPosition(cell)
    local x, y, z = GridCoordinates.ToWorld(cell.col, cell.row, cell.elevation,
        MapConfig.TILE_SIZE, MapConfig.HEIGHT_STEP)
    return x, y, z + MapConfig.TILE_TOP
end

--- Reads the properties, places the player on a tile and connects the input.
function PlayerController:OnActivate()
    -- Copy the tunable values: self.Properties is never written at runtime.
    self.stepDuration = math.max(self.Properties.StepDuration, 0.0)
    self.modelYawOffset = math.rad(self.Properties.ModelYawOffset)
    self.stickConfig = {
        deadZone = self.Properties.JoystickDeadZone,
        settleDelay = self.Properties.JoystickSettleDelay,
        hysteresisDeg = self.Properties.JoystickHysteresisDeg,
    }

    self.modelEntity = self.Properties.ModelEntity
    if self.modelEntity == nil or not self.modelEntity:IsValid() then
        Debug.Warning(false, "PlayerController: ModelEntity is missing; the walk animation will not play")
        self.modelEntity = nil
    end

    self.stickX = 0.0
    self.stickY = 0.0
    self.stickState = HexMovement.CreateJoystickState()
    self.step = nil -- step in progress, nil while the player is idle
    self.tickHandler = nil

    -- Private copy of the map: the generator is deterministic, so it matches
    -- the one MapSpawner builds without sharing any table between components.
    self.map = RectMapGenerator.Generate(MapConfig, Decorations)

    self:PlaceOnStartCell()
    self:ConnectInput()
end

--- Disconnects every bus handler and releases the instance data.
function PlayerController:OnDeactivate()
    if self.tickHandler ~= nil then
        self.tickHandler:Disconnect()
        self.tickHandler = nil
    end

    for _, handler in ipairs(self.inputHandlers or {}) do
        handler:Disconnect()
    end
    self.inputHandlers = nil
    self.inputListeners = nil

    if self.step ~= nil then
        self:SetWalking(false)
        self.step = nil
    end

    self.map = nil
    self.cell = nil
    self.stickState = nil
    self.modelEntity = nil
end

--- Snaps the player to the walkable tile nearest to its position in the level.
function PlayerController:PlaceOnStartCell()
    local col, row = 0, 0
    local position = TransformBus.Event.GetWorldTranslation(self.entityId)
    if position ~= nil then
        local grid = GridCoordinates.FromWorld(position.x, position.y, position.z,
            MapConfig.TILE_SIZE, MapConfig.HEIGHT_STEP)
        if grid ~= nil then
            col, row = grid.col, grid.row
        end
    end

    self:PlaceOnCell(col, row)
end

--- Snaps the player to the walkable tile nearest to a grid position.
-- @param col number: desired column
-- @param row number: desired row
function PlayerController:PlaceOnCell(col, row)
    self.cell = HexMovement.FindStartCell(self.map, col, row)
    if self.cell == nil then
        Debug.Warning(false, "PlayerController: the map has no cells; movement is disabled")
        return
    end

    TransformBus.Event.SetWorldTranslation(self.entityId, Vector3(standingPosition(self.cell)))
end

--- Creates one listener per input event and connects it to the input bus.
function PlayerController:ConnectInput()
    self.inputListeners = {}
    self.inputHandlers = {}

    --- Connects a listener table to a named input event and keeps both alive.
    -- @param eventName string: event name from the input bindings
    -- @param listener table: table implementing OnPressed / OnHeld / OnReleased
    local function connect(eventName, listener)
        table.insert(self.inputListeners, listener)
        table.insert(self.inputHandlers,
            InputEventNotificationBus.Connect(listener, InputEventNotificationId(eventName)))
    end

    local controller = self

    connect("EnterMap", {
        --- Travels through the exit under the player, if any.
        -- @param listener table: this listener (unused)
        -- @param value number: input value (unused)
        OnPressed = function(listener, value)
            controller:TryEnterMap()
        end,
    })

    for _, direction in ipairs(DIRECTION_EVENTS) do
        connect(direction, {
            --- One step per key press; holding the key does not repeat.
            -- @param listener table: this listener (unused)
            -- @param value number: input value (unused)
            OnPressed = function(listener, value)
                controller:TryStep(direction)
            end,
        })
    end

    for eventName, field in pairs(AXIS_EVENTS) do
        --- Caches the new axis value.
        -- @param listener table: this listener (unused)
        -- @param value number: axis value
        local function update(listener, value)
            controller:SetStickAxis(field, value)
        end

        connect(eventName, {
            OnPressed = update,
            OnHeld = update,
            --- Clears the axis when it goes back inside the binding dead zone.
            -- @param listener table: this listener (unused)
            -- @param value number: input value (unused)
            OnReleased = function(listener, value)
                controller:SetStickAxis(field, 0.0)
            end,
        })
    end
end

--- Stores one stick axis and re-arms the stick when it is centered.
-- @param field string: "stickX" or "stickY"
-- @param value number: axis value
function PlayerController:SetStickAxis(field, value)
    self[field] = value

    -- Re-arm from the event itself: no tick runs while the stick is latched.
    if HexMovement.IsInDeadZone(self.stickX, self.stickY, self.stickConfig.deadZone) then
        self.stickState = HexMovement.CreateJoystickState()
    end

    self:RefreshTick()
end

--- Starts a step towards an adjacent tile, if the player is idle and may enter it.
-- @param direction string: "NWest", "North", "NEast", "SWest", "South" or "SEast"
-- @return boolean: true when the step started
function PlayerController:TryStep(direction)
    if self.step ~= nil or self.cell == nil then
        return false
    end

    local target = HexMovement.ValidateStep(self.map, self.cell.col, self.cell.row, direction)
    if target == nil then
        return false
    end

    local fromX, fromY, fromZ = standingPosition(self.cell)
    local toX, toY, toZ = standingPosition(target)

    -- Face the destination: Z rotation that brings local +Y onto the step vector.
    local yaw = atan2(fromX - toX, toY - fromY) + self.modelYawOffset
    TransformBus.Event.SetWorldRotation(self.entityId, Vector3(0.0, 0.0, yaw))

    self.step = {
        target = target,
        fromX = fromX, fromY = fromY, fromZ = fromZ,
        toX = toX, toY = toY, toZ = toZ,
        elapsed = 0.0,
    }
    self:SetWalking(true)
    self:RefreshTick()
    return true
end

--- Travels to the neighbor map if the player is idle on an exit tile.
-- The map spawner rebuilds the visible map and this component rebuilds its
-- private copy of the same map.
-- @return boolean: true when the map changed
function PlayerController:TryEnterMap()
    if self.step ~= nil or self.cell == nil or self.cell.exit == nil then
        return false
    end

    if MapEvents == nil or MapEvents.Broadcast.LoadMap == nil then
        Debug.Error(false, "PlayerController: MapEvents.LoadMap is not available; check MapEvents.scriptevents and MapEventsAsset")
        return false
    end

    local exit = self.cell.exit
    local mapX, mapY = RectMapGenerator.NeighborMap(self.map, exit)
    if MapEvents.Broadcast.LoadMap(mapX, mapY) ~= true then
        Debug.Error(false, "PlayerController: no map spawner loaded the new map; check its MapEventsAsset")
        return false
    end

    self.map = RectMapGenerator.Generate(MapConfig, Decorations, mapX, mapY)
    local col, row = RectMapGenerator.ArrivalPosition(self.map, exit)
    self:PlaceOnCell(col, row)
    return true
end

--- Moves the player along the step in progress and finishes it on arrival.
-- @param dt number: elapsed time in seconds
function PlayerController:AdvanceStep(dt)
    local step = self.step
    step.elapsed = step.elapsed + dt

    local t = 1.0
    if self.stepDuration > 0.0 then
        t = math.min(step.elapsed / self.stepDuration, 1.0)
    end

    TransformBus.Event.SetWorldTranslation(self.entityId, Vector3(
        step.fromX + (step.toX - step.fromX) * t,
        step.fromY + (step.toY - step.fromY) * t,
        step.fromZ + (step.toZ - step.fromZ) * t))

    if t >= 1.0 then
        self.cell = step.target
        self.step = nil
        self:SetWalking(false)
    end
end

--- Sets the walk parameter of the model's AnimGraph.
-- @param walking boolean: true to walk, false to return to idle
function PlayerController:SetWalking(walking)
    if self.modelEntity ~= nil then
        AnimGraphComponentRequestBus.Event.SetNamedParameterBool(self.modelEntity, MOVE_PARAMETER, walking)
    end
end

--- Connects TickBus only while a step is in progress or the stick is settling.
function PlayerController:RefreshTick()
    local stickPending = not self.stickState.latched
        and not HexMovement.IsInDeadZone(self.stickX, self.stickY, self.stickConfig.deadZone)

    if self.step ~= nil or stickPending then
        if self.tickHandler == nil then
            self.tickHandler = TickBus.Connect(self)
        end
    elseif self.tickHandler ~= nil then
        self.tickHandler:Disconnect()
        self.tickHandler = nil
    end
end

--- Per-frame update: walks the current step, or reads the stick while idle.
-- @param dt number: elapsed time in seconds
-- @param time ScriptTimePoint: current time (unused)
function PlayerController:OnTick(dt, time)
    if self.step ~= nil then
        self:AdvanceStep(dt)
    else
        -- The stick is only evaluated while idle, so a push made during a step
        -- is still honored when the player arrives.
        local state, direction = HexMovement.UpdateJoystick(
            self.stickState, self.stickX, self.stickY, dt, self.stickConfig)
        self.stickState = state
        if direction ~= nil then
            self:TryStep(direction)
        end
    end

    self:RefreshTick()
end

return PlayerController
