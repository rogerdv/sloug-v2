-- NPC movement view controller, attached to the root child entity of NPC prefabs.
-- Receives ActorEvents addressed to this entity's EntityId:
--   BindActor(actorId, isPlayer, col, row, mapX, mapY): binds the simulation actor
--     and snaps the entity to its starting tile on map (mapX, mapY).
--   ActorStepped(actorId, col, row): interpolates the entity from its current
--     world position to the destination tile and rotates it to face the step.
--   ActorDamaged(actorId, amount, hpLeft, damageType): informational, no visual
--     reaction is required for NPCs.
--   ActorDied(actorId): stops any step in progress before the ticket is despawned.
--   The remaining ActorEvents methods (ActorStats, TurnStarted, ActionRejected and
--   ActorRegistered) are no-ops because only the player uses those notifications.
--
-- TickBus is connected only while a step is in progress and disconnected as soon
-- as the step finishes. All communication goes through EBus/ScriptEvents.

local MapConfig = require("Assets.Scripts.Globals.MapConfig")
local Decorations = require("Assets.Scripts.data.Decorations")
local RectMapGenerator = require("Assets.Scripts.sim.RectMapGenerator")
local GridCoordinates = require("Assets.Scripts.Utils.GridCoordinates")
local HexMovement = require("Assets.Scripts.sim.HexMovement")

local NpcController = {
    Properties = {
        StepDuration = {
            default = 0.6,
            description = "Seconds needed to walk from one tile to the adjacent one",
        },
        ModelYawOffset = {
            default = 0.0,
            description = "Extra rotation in degrees around Z to align the model forward with local +Y",
        },
        HasWalkAnimation = {
            default = false,
            description = "Set the walk AnimGraph parameter on this entity while stepping (requires AnimGraph on this entity)",
        },
        WalkParameter = {
            default = "Move",
            description = "Boolean AnimGraph parameter name used when HasWalkAnimation is true",
        },
        ActorEventsAsset = {
            default = ScriptEventsAssetRef(),
            description = "ActorEvents.scriptevents asset, used to receive BindActor and ActorStepped",
        },
    },
}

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

--- World position where an NPC stands on a cell (top face of the tile).
-- @param cell table: map cell with col, row and elevation
-- @return number, number, number: world x, y, z
local function standingPosition(cell)
    local x, y, z = GridCoordinates.ToWorld(cell.col, cell.row, cell.elevation,
        MapConfig.TILE_SIZE, MapConfig.HEIGHT_STEP)
    return x, y, z + MapConfig.TILE_TOP
end

--- Copies properties, connects ActorEvents on this entity and initializes fields.
function NpcController:OnActivate()
    self.stepDuration = math.max(0.0, self.Properties.StepDuration or 0.6)
    self.modelYawOffset = math.rad(self.Properties.ModelYawOffset or 0.0)
    self.hasWalkAnimation = self.Properties.HasWalkAnimation == true
    self.walkParameter = self.Properties.WalkParameter or "Move"

    self.actorId = nil
    self.step = nil
    self.cell = nil
    self.map = nil
    self.mapX = 0
    self.mapY = 0
    self.tickHandler = nil
    self.actorEventsHandler = nil
    self.actorEventsHandlerTable = nil

    if ActorEvents == nil or ActorEvents.Connect == nil then
        Debug.Warning(false, "NpcController: ActorEvents is not registered; set ActorEventsAsset to bind and move NPCs")
        return
    end

    local controller = self
    self.actorEventsHandlerTable = {
        --- Receives BindActor addressed to this NPC entity.
        -- @param handler table: handler table (unused)
        -- @param actorId number: simulation actor id
        -- @param isPlayer boolean: true for the player, false for NPCs
        -- @param col number: starting column
        -- @param row number: starting row
        -- @param mapX number: world map column
        -- @param mapY number: world map row
        -- @return nil
        BindActor = function(handler, actorId, isPlayer, col, row, mapX, mapY)
            return controller:OnBindActor(actorId, isPlayer, col, row, mapX, mapY)
        end,
        --- Receives ActorStepped addressed to this NPC entity.
        -- @param handler table: handler table (unused)
        -- @param actorId number: simulation actor id
        -- @param col number: destination column
        -- @param row number: destination row
        -- @return nil
        ActorStepped = function(handler, actorId, col, row)
            return controller:OnActorStepped(actorId, col, row)
        end,
        --- Receives ActorDamaged addressed to this NPC entity.
        -- @param handler table: handler table (unused)
        -- @param actorId number: damaged actor id
        -- @param amount number: HP lost
        -- @param hpLeft number: HP remaining
        -- @param damageType string: damage type id
        -- @return nil
        ActorDamaged = function(handler, actorId, amount, hpLeft, damageType)
            return controller:OnActorDamaged(actorId, amount, hpLeft, damageType)
        end,
        --- Receives ActorDied addressed to this NPC entity.
        -- @param handler table: handler table (unused)
        -- @param actorId number: dead actor id
        -- @return nil
        ActorDied = function(handler, actorId)
            return controller:OnActorDied(actorId)
        end,
        --- Receives ActorStats if the event is ever addressed to this NPC entity (ignored).
        -- @param handler table: handler table (unused)
        -- @param actorId number: actor id the stats belong to
        -- @param hp number: current health points
        -- @param maxHp number: maximum health points
        -- @param energy number: current energy
        -- @param maxEnergy number: maximum energy
        -- @param level number: character level
        -- @param xp number: accumulated experience points
        -- @param attributePoints number: unspent attribute points
        -- @param abilityPoints number: unspent ability points
        -- @return nil
        ActorStats = function(handler, actorId, hp, maxHp, energy, maxEnergy, level, xp, attributePoints, abilityPoints)
        end,
        --- Receives TurnStarted if the event is ever addressed to this NPC entity (ignored).
        -- @param handler table: handler table (unused)
        -- @param actorId number: actor id starting its turn
        -- @param turnNumber number: round number
        -- @param isPlayerTurn boolean: true at the start of a player phase
        -- @return nil
        TurnStarted = function(handler, actorId, turnNumber, isPlayerTurn)
        end,
        --- Receives ActionRejected if the event is ever addressed to this NPC entity (ignored).
        -- @param handler table: handler table (unused)
        -- @param reason string: rejection reason from the simulation
        -- @return nil
        ActionRejected = function(handler, reason)
        end,
        --- Receives ActorRegistered if the event is ever addressed to this NPC entity (ignored).
        -- @param handler table: handler table (unused)
        -- @param actorId number: spawn actor id
        -- @param entity EntityId: spawned actor entity id
        -- @param isEnemy boolean: true for enemy NPCs
        -- @param col number: spawn column
        -- @param row number: spawn row
        -- @return nil
        ActorRegistered = function(handler, actorId, entity, isEnemy, col, row)
        end,
    }
    self.actorEventsHandler = ActorEvents.Connect(self.actorEventsHandlerTable, self.entityId)
end

--- Disconnects every bus handler, stops movement and releases instance data.
function NpcController:OnDeactivate()
    if self.tickHandler ~= nil then
        self.tickHandler:Disconnect()
        self.tickHandler = nil
    end
    if self.actorEventsHandler ~= nil then
        self.actorEventsHandler:Disconnect()
        self.actorEventsHandler = nil
    end
    self.actorEventsHandlerTable = nil

    if self.step ~= nil then
        self.step = nil
        self:SetWalking(false)
    end

    self.map = nil
    self.cell = nil
    self.actorId = nil
    self.tickHandler = nil
    self.actorEventsHandler = nil
end

--- Binds the NPC actor id and snaps its transform to the walkable cell on the given map.
-- Idempotent: repeated BindActor calls re-snap without leaving a step running.
-- @param actorId number: simulation actor id
-- @param isPlayer boolean: true for the player (unused by NPCs, kept for the bus signature)
-- @param col number: grid column
-- @param row number: grid row
-- @param mapX number: world map column
-- @param mapY number: world map row
function NpcController:OnBindActor(actorId, isPlayer, col, row, mapX, mapY)
    if self.tickHandler ~= nil then
        self.tickHandler:Disconnect()
        self.tickHandler = nil
    end
    if self.step ~= nil then
        self.step = nil
        self:SetWalking(false)
    end

    self.actorId = actorId
    self.mapX = mapX or 0
    self.mapY = mapY or 0
    self.map = RectMapGenerator.Generate(MapConfig, Decorations, self.mapX, self.mapY)

    local cell = nil
    if type(col) == "number" and type(row) == "number" then
        cell = RectMapGenerator.GetCell(self.map, col, row)
        if cell == nil then
            cell = HexMovement.FindStartCell(self.map, col, row)
        end
    end
    self.cell = cell

    if cell ~= nil then
        TransformBus.Event.SetWorldTranslation(self.entityId, Vector3(standingPosition(cell)))
        TransformBus.Event.SetWorldRotation(self.entityId, Vector3(0.0, 0.0, 0.0))
    end
end

--- Receives damage notifications for NPCs (no visual reaction is required).
-- @param actorId number: damaged actor id
-- @param amount number: HP lost
-- @param hpLeft number: HP remaining
-- @param damageType string: damage type id
function NpcController:OnActorDamaged(actorId, amount, hpLeft, damageType)
    -- Damage feedback is not shown on NPCs; the callback only prevents the Lua
    -- EBus handler from receiving an event without a bound function.
end

--- Stops movement and clears the binding when this NPC dies.
-- GameDirector despawns the entity ticket right after delivering ActorDied.
-- @param actorId number: dead actor id
function NpcController:OnActorDied(actorId)
    if self.actorId == nil or actorId ~= self.actorId then
        return
    end
    if self.tickHandler ~= nil then
        self.tickHandler:Disconnect()
        self.tickHandler = nil
    end
    if self.step ~= nil then
        self.step = nil
        self:SetWalking(false)
    end
    self.actorId = nil
end

--- Starts an interpolated step to (col, row) when this NPC's actorId matches.
-- @param actorId number: simulation actor id that moved
-- @param col number: destination column
-- @param row number: destination row
function NpcController:OnActorStepped(actorId, col, row)
    if self.actorId == nil or actorId ~= self.actorId or self.map == nil then
        return
    end

    local targetCell = RectMapGenerator.GetCell(self.map, col, row)
    if targetCell == nil then
        return
    end

    local fromX, fromY, fromZ
    local position = TransformBus.Event.GetWorldTranslation(self.entityId)
    if position ~= nil then
        fromX, fromY, fromZ = position.x, position.y, position.z
    elseif self.cell ~= nil then
        fromX, fromY, fromZ = standingPosition(self.cell)
    else
        fromX, fromY, fromZ = standingPosition(targetCell)
    end

    local toX, toY, toZ = standingPosition(targetCell)
    local dx, dy = toX - fromX, toY - fromY
    if dx * dx + dy * dy > 0.00000001 then
        local yaw = atan2(fromX - toX, toY - fromY) + self.modelYawOffset
        TransformBus.Event.SetWorldRotation(self.entityId, Vector3(0.0, 0.0, yaw))
    end

    self.step = {
        target = targetCell,
        fromX = fromX, fromY = fromY, fromZ = fromZ,
        toX = toX, toY = toY, toZ = toZ,
        elapsed = 0.0,
    }
    self:SetWalking(true)

    if self.tickHandler == nil then
        self.tickHandler = TickBus.Connect(self)
    end
end

--- Per-frame update while stepping; disconnects TickBus once the step finishes.
-- @param dt number: elapsed time in seconds
-- @param time ScriptTimePoint: current time (unused)
function NpcController:OnTick(dt, time)
    if self.step ~= nil then
        self:AdvanceStep(dt)
    end
    if self.step == nil and self.tickHandler ~= nil then
        self.tickHandler:Disconnect()
        self.tickHandler = nil
    end
end

--- Advances the interpolated step in progress by dt seconds.
-- @param dt number: elapsed time in seconds
function NpcController:AdvanceStep(dt)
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

--- Sets the optional walk boolean parameter on this entity's AnimGraph.
-- Only called when HasWalkAnimation is enabled on the prefab.
-- @param walking boolean: true to walk, false to return to idle
function NpcController:SetWalking(walking)
    if not self.hasWalkAnimation or self.walkParameter == nil or self.walkParameter == "" then
        return
    end
    if AnimGraphComponentRequestBus ~= nil and AnimGraphComponentRequestBus.Event ~= nil
        and AnimGraphComponentRequestBus.Event.SetNamedParameterBool ~= nil then
        AnimGraphComponentRequestBus.Event.SetNamedParameterBool(self.entityId, self.walkParameter, walking)
    end
end

return NpcController
