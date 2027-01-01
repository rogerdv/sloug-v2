-- Player movement, input and turn-based command controller.
--
-- Two operating modes:
--   * Director mode (default when GameDirectorEntity is valid and PlayerEvents /
--     ActorEvents are registered): movement, attacks, abilities and end-turn
--     requests are sent through PlayerEvents (addressed to GameDirectorEntity)
--     and confirmed back through ActorEvents (addressed to this entityId).
--   * Local fallback mode (missing bus assets or missing GameDirectorEntity):
--     the player still walks locally and travels between maps with MapEvents,
--     while combat actions are disabled. A single Debug.Warning explains why.
--
-- Input events (defined in PlayerInput.inputbindings):
--   Q = NWest, W = North, E = NEast, A = SWest, S = South, D = SEast.
--   Gamepad left stick (JoystickX / JoystickY): one step per push; the stick
--   must return to the center before it can trigger another step.
--   Tab / gamepad Select (ToggleSelector): cycle living enemy targets.
--   Space / gamepad R1 (Attack): basic weapon attack on selected target.
--   F / gamepad X (CastAbility): use the selected ability of the hotbar.
--   C / gamepad B (NextAbility): select the next ability in the hotbar.
--   R / gamepad Y (EndTurn): end the player's turn.
--
-- Enter / gamepad A (EnterMap, defined in GameInput.inputbindings) travels to the
-- neighbor map while the player stands idle on an exit tile; in director mode it
-- also notifies GameDirector with PlayerEvents.MapEntered.

local MapConfig = require("Assets.Scripts.Globals.MapConfig")
local SpawnableAsset = require("Assets.Scripts.Globals.SpawnableAsset")
local Decorations = require("Assets.Scripts.data.Decorations")
local Abilities = require("Assets.Scripts.data.Abilities")
local Classes = require("Assets.Scripts.data.Classes")
local RectMapGenerator = require("Assets.Scripts.sim.RectMapGenerator")
local GridCoordinates = require("Assets.Scripts.Utils.GridCoordinates")
local HexMovement = require("Assets.Scripts.sim.HexMovement")
local AbilitySystem = require("Assets.Scripts.sim.AbilitySystem")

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
        ClassId = {
            default = "mage",
            description = "Player class id from data/Classes.lua, used to build the default ability hotbar and to pick the class visual prefab (Classes[classId].prefab)",
        },
        GameDirectorEntity = {
            default = EntityId(),
            description = "Entity running GameDirector.lua; required for turn-based movement and combat",
        },
        AbilityHotbar = {
            default = "",
            description = "Optional comma-separated ability ids overriding the default active/sustained class hotbar",
        },
        PlayerEventsAsset = {
            default = ScriptEventsAssetRef(),
            description = "PlayerEvents.scriptevents asset, used to send player action requests to GameDirector",
        },
        ActorEventsAsset = {
            default = ScriptEventsAssetRef(),
            description = "ActorEvents.scriptevents asset, used to receive BindActor, steps, stats and turn events",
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

--- Trims leading and trailing whitespace from a string.
-- @param text string: input text
-- @return string: trimmed text
local function trim(text)
    return (string.gsub(text, "^%s+", ""):gsub("%s+$", ""))
end

--- Checks whether a value is a valid O3DE EntityId.
-- @param entity EntityId or nil: candidate entity id
-- @return boolean: true when non-nil and IsValid() is true
local function isValidEntity(entity)
    if entity == nil then
        return false
    end
    return entity:IsValid()
end

--- Builds the hotbar array: explicit CSV list if non-empty, else active/sustained class abilities.
-- @param classId string: player class id from data/Classes.lua
-- @param csv string or nil: comma-separated ability ids from AbilityHotbar property
-- @return table: ordered array of ability id strings
local function buildAbilityBar(classId, csv)
    local bar = {}
    if type(csv) == "string" and csv ~= "" then
        for token in string.gmatch(csv, "([^,]+)") do
            local abilityId = trim(token)
            if abilityId ~= "" and Abilities[abilityId] ~= nil then
                bar[#bar + 1] = abilityId
            end
        end
        if #bar > 0 then
            return bar
        end
    end

    local classIds = AbilitySystem.GetClassAbilityIds(classId) or {}
    for _, abilityId in ipairs(classIds) do
        local def = Abilities[abilityId]
        if def ~= nil and (def.kind == "active" or def.kind == "sustained") then
            bar[#bar + 1] = abilityId
        end
    end
    return bar
end

--- Reads the properties, places the player on a tile, connects input and the event bus.
function PlayerController:OnActivate()
    -- Copy the tunable values: self.Properties is never written at runtime.
    self.stepDuration = math.max(self.Properties.StepDuration, 0.0)
    self.modelYawOffset = math.rad(self.Properties.ModelYawOffset)
    self.stickConfig = {
        deadZone = self.Properties.JoystickDeadZone,
        settleDelay = self.Properties.JoystickSettleDelay,
        hysteresisDeg = self.Properties.JoystickHysteresisDeg,
    }

    self.active = true
    self.modelEntity = self.Properties.ModelEntity
    self.defaultModelEntity = self.modelEntity
    if self.modelEntity == nil or not self.modelEntity:IsValid() then
        Debug.Warning(false, "PlayerController: ModelEntity is missing; the walk animation will not play")
        self.modelEntity = nil
        self.defaultModelEntity = nil
    end
    self.visualMediator = nil
    self.visualTicket = nil
    self.visualTicketId = nil
    self.visualSpawnHandler = nil
    self.visualSpawnListener = nil

    self.classId = self.Properties.ClassId
    if type(self.classId) ~= "string" or self.classId == "" then
        self.classId = "mage"
    end
    self.abilityBar = buildAbilityBar(self.classId, self.Properties.AbilityHotbar)
    self.selectedAbilityIndex = #self.abilityBar > 0 and 1 or 0
    self.selectedTargetIndex = 1

    self.playerStats = nil
    self.inventory = nil
    self.actorId = nil
    self.awaitingMove = false
    self.isDead = false
    self.isPlayerTurn = true
    self.turnNumber = 1
    self.lastRejectionReason = nil
    self.lastDamage = nil
    self.warningsIssued = {}
    self.enemyCells = {}
    self.enemyEntities = {}
    self.enemyAlive = {}
    self.enemyOrder = {}

    self.stickX = 0.0
    self.stickY = 0.0
    self.stickState = HexMovement.CreateJoystickState()
    self.step = nil -- step in progress, nil while the player is idle
    self.tickHandler = nil
    self.actorEventsHandler = nil
    self.actorEventsHandlerTable = nil
    self.mapX = 0
    self.mapY = 0

    -- Private copy of the map: the generator is deterministic, so it matches
    -- the one MapSpawner and GameDirector build without sharing tables.
    self.map = RectMapGenerator.Generate(MapConfig, Decorations, self.mapX, self.mapY)

    self:PlaceOnStartCell()
    self:ConnectInput()
    self:ConnectDirectorBus()
    self:StartClassVisualSpawn()
end

--- Disconnects every bus handler and releases the instance data.
function PlayerController:OnDeactivate()
    self.active = false

    if self.tickHandler ~= nil then
        self.tickHandler:Disconnect()
        self.tickHandler = nil
    end

    for _, handler in ipairs(self.inputHandlers or {}) do
        handler:Disconnect()
    end
    self.inputHandlers = nil
    self.inputListeners = nil

    if self.actorEventsHandler ~= nil then
        self.actorEventsHandler:Disconnect()
        self.actorEventsHandler = nil
    end
    self.actorEventsHandlerTable = nil

    if self.step ~= nil then
        self:SetWalking(false)
        self.step = nil
    end

    if self.visualSpawnHandler ~= nil then
        self.visualSpawnHandler:Disconnect()
        self.visualSpawnHandler = nil
    end
    self.visualSpawnListener = nil
    if self.visualMediator ~= nil and self.visualTicket ~= nil then
        self.visualMediator:Despawn(self.visualTicket)
    end
    self.visualMediator = nil
    self.visualTicket = nil
    self.visualTicketId = nil

    self.map = nil
    self.cell = nil
    self.stickState = nil
    self.modelEntity = nil
    self.defaultModelEntity = nil
    self.gameDirectorEntity = nil
    self.inventory = nil
    self.playerStats = nil
    self.enemyCells = nil
    self.enemyEntities = nil
    self.enemyAlive = nil
    self.enemyOrder = nil
    self.abilityBar = nil
    self.warningsIssued = nil
    self.actorId = nil
    self.awaitingMove = false
    self.directorMode = false
end

--- Logs a warning once per key during this activation.
-- @param key string: warning identifier
-- @param message string: warning text
function PlayerController:WarnOnce(key, message)
    if self.warningsIssued == nil then
        self.warningsIssued = {}
    end
    if not self.warningsIssued[key] then
        self.warningsIssued[key] = true
        Debug.Warning(false, message)
    end
end

--- Connects ActorEvents on this entity and enables director mode when prerequisites exist.
-- Otherwise leaves directorMode = false and warns once (local fallback mode).
function PlayerController:ConnectDirectorBus()
    self.directorMode = false

    local gdEntity = self.Properties.GameDirectorEntity
    local gdValid = gdEntity ~= nil and gdEntity:IsValid()
    if not gdValid then
        self:WarnOnce("GameDirectorEntityMissing",
            "PlayerController: GameDirectorEntity is missing or invalid; using local movement without turn combat")
        return
    end
    if PlayerEvents == nil or PlayerEvents.Event == nil
        or ActorEvents == nil or ActorEvents.Connect == nil then
        self:WarnOnce("PlayerBusesMissing",
            "PlayerController: PlayerEvents/ActorEvents is not registered; set the .scriptevents assets (using local movement)")
        return
    end

    self.gameDirectorEntity = gdEntity
    self.directorMode = true

    local controller = self
    self.actorEventsHandlerTable = {
        --- Receives BindActor addressed to the player entity.
        -- @param handler table: handler table (unused)
        -- @param actorId number: player actor id in the simulation
        -- @param isPlayer boolean: true when this is the player
        -- @param col number: initial column
        -- @param row number: initial row
        -- @param mapX number: world map column
        -- @param mapY number: world map row
        -- @return nil
        BindActor = function(handler, actorId, isPlayer, col, row, mapX, mapY)
            return controller:OnBindActor(actorId, isPlayer, col, row, mapX, mapY)
        end,
        --- Receives ActorStepped addressed to the player entity (player or copied NPC steps).
        -- @param handler table: handler table (unused)
        -- @param actorId number: actor id that stepped
        -- @param col number: destination column
        -- @param row number: destination row
        -- @return nil
        ActorStepped = function(handler, actorId, col, row)
            return controller:OnActorStepped(actorId, col, row)
        end,
        --- Receives ActorStats for the player.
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
            return controller:OnActorStats(actorId, hp, maxHp, energy, maxEnergy, level, xp, attributePoints, abilityPoints)
        end,
        --- Begin a new player inventory snapshot.
        -- @param handler table: bus handler (unused)
        -- @param revision number: snapshot version
        -- @param weight number: total carried weight
        -- @param limit number: maximum weight
        InventoryReset = function(handler, revision, weight, limit)
            controller.inventory = { revision = revision, weight = weight, limit = limit, items = {} }
        end,
        --- Store a single entry for the current snapshot.
        -- @param handler table: bus handler (unused)
        -- @param revision number: snapshot version
        -- @param index number: inventory position
        -- @param id string: item definition
        -- @param name string: display name
        -- @param tier string: item tier
        -- @param rarity string: item rarity
        -- @param count number: units
        -- @param weight number: unit weight
        -- @param price number: unit price
        -- @param slot string: equipped slot or empty
        InventoryEntry = function(handler, revision, index, id, name, tier, rarity, count, weight, price, slot)
            local inventory = controller.inventory
            if inventory and revision == inventory.revision then
                inventory.items[index] = { definitionId = id, name = name, tier = tier, rarity = rarity,
                    count = count, weight = weight, price = price, slot = slot }
            end
        end,
        --- Receives ActorDamaged addressed to this entity (or copied NPC damage).
        -- @param handler table: handler table (unused)
        -- @param actorId number: damaged actor id
        -- @param amount number: HP lost
        -- @param hpLeft number: HP remaining
        -- @param damageType string: damage type id
        -- @return nil
        ActorDamaged = function(handler, actorId, amount, hpLeft, damageType)
            return controller:OnActorDamaged(actorId, amount, hpLeft, damageType)
        end,
        --- Receives ActorDied addressed to this entity (or copied NPC death).
        -- @param handler table: handler table (unused)
        -- @param actorId number: dead actor id
        -- @return nil
        ActorDied = function(handler, actorId)
            return controller:OnActorDied(actorId)
        end,
        --- Receives TurnStarted addressed to the player entity.
        -- @param handler table: handler table (unused)
        -- @param actorId number: actor id starting its turn
        -- @param turnNumber number: round number
        -- @param isPlayerTurn boolean: true at the start of a player phase
        -- @return nil
        TurnStarted = function(handler, actorId, turnNumber, isPlayerTurn)
            return controller:OnTurnStarted(actorId, turnNumber, isPlayerTurn)
        end,
        --- Receives ActionRejected addressed to the player entity.
        -- @param handler table: handler table (unused)
        -- @param reason string: rejection reason from the simulation
        -- @return nil
        ActionRejected = function(handler, reason)
            return controller:OnActionRejected(reason)
        end,
        --- Receives ActorRegistered for spawned NPCs on the player entity.
        -- @param handler table: handler table (unused)
        -- @param actorId number: NPC actor id
        -- @param entity EntityId: NPC root entity id
        -- @param isEnemy boolean: true for enemy NPCs
        -- @param col number: NPC column
        -- @param row number: NPC row
        -- @return nil
        ActorRegistered = function(handler, actorId, entity, isEnemy, col, row)
            return controller:OnActorRegistered(actorId, entity, isEnemy, col, row)
        end,
    }
    self.actorEventsHandler = ActorEvents.Connect(self.actorEventsHandlerTable, self.entityId)
end

--- Spawns the class visual prefab declared in Classes[classId].prefab as a child of this entity.
-- Empty paths or resolution failures leave the existing ModelEntity in place (warn once on failure).
-- The prefab is only spawned when the default ModelEntity can be deactivated afterwards, so a
-- successful spawn never leaves two avatars visible at the same time.
function PlayerController:StartClassVisualSpawn()
    local classDef = Classes[self.classId]
    local prefabPath = classDef ~= nil and classDef.prefab or ""
    if type(prefabPath) ~= "string" or prefabPath == "" then
        return
    end

    if isValidEntity(self.defaultModelEntity)
        and (GameEntityContextRequestBus == nil or GameEntityContextRequestBus.Broadcast == nil
            or GameEntityContextRequestBus.Broadcast.DeactivateGameEntity == nil) then
        self:WarnOnce("ClassPrefabDeactivate",
            "PlayerController: GameEntityContextRequestBus.DeactivateGameEntity is unavailable; using ModelEntity for class '"
            .. tostring(self.classId) .. "'")
        return
    end
    if SpawnableScriptMediator == nil or SpawnableScriptNotificationsBus == nil
        or SpawnableScriptNotificationsBus.Connect == nil then
        self:WarnOnce("ClassPrefabBus",
            "PlayerController: SpawnableScriptMediator or SpawnableScriptNotificationsBus is unavailable; using ModelEntity for class '"
            .. tostring(self.classId) .. "'")
        return
    end

    local asset, productPath, reason = SpawnableAsset.ResolvePrefab(prefabPath)
    if asset == nil then
        self:WarnOnce("ClassPrefab." .. tostring(self.classId),
            "PlayerController: cannot resolve prefab '" .. tostring(prefabPath) .. "' for class '"
            .. tostring(self.classId) .. "' (catalog path '" .. tostring(productPath) .. "': "
            .. tostring(reason) .. "); using ModelEntity")
        return
    end

    self.visualMediator = SpawnableScriptMediator()
    local ticket = self.visualMediator:CreateSpawnTicket(asset)
    if ticket == nil then
        self.visualMediator = nil
        self:WarnOnce("ClassPrefabTicket." .. tostring(self.classId),
            "PlayerController: CreateSpawnTicket failed for class prefab '" .. tostring(prefabPath)
            .. "'; using ModelEntity")
        return
    end

    local ticketId = ticket:GetId()
    local controller = self
    local handlerTable = {
        --- Receives the spawned class visual entities for this ticket.
        -- @param handler table: handler table (unused)
        -- @param spawnTicket EntitySpawnTicket: ticket that finished spawning
        -- @param entityList table: spawned entities (ContainerEntity followed by visual root)
        -- @return nil
        OnSpawn = function(handler, spawnTicket, entityList)
            return controller:OnClassVisualSpawn(ticketId, spawnTicket, entityList)
        end,
    }
    local connection = SpawnableScriptNotificationsBus.Connect(handlerTable, ticketId)
    self.visualSpawnHandler = connection
    -- The EBus connection alone does not keep the Lua OnSpawn closure alive.
    self.visualSpawnListener = handlerTable
    self.visualTicket = ticket
    self.visualTicketId = ticketId

    local spawned = self.visualMediator:SpawnAndParentAndTransform(
        ticket, self.entityId, Vector3(0.0, 0.0, 0.0), Vector3(0.0, 0.0, 0.0), 1.0)
    if not spawned then
        connection:Disconnect()
        self.visualSpawnHandler = nil
        self.visualSpawnListener = nil
        self.visualTicket = nil
        self.visualTicketId = nil
        self.visualMediator = nil
        self:WarnOnce("ClassPrefabSpawnFailed." .. tostring(self.classId),
            "PlayerController: SpawnAndParentAndTransform failed for class prefab '"
            .. tostring(prefabPath) .. "'; using ModelEntity")
    end
end

--- Handles SpawnableScriptNotificationsBus.OnSpawn for the class visual prefab ticket.
-- Disconnects the per-ticket handler, resolves the spawned visual root entity, deactivates the
-- level's default ModelEntity and points walking animations to the spawned visual root.
-- @param expectedTicketId number: ticket id captured when connecting the bus
-- @param spawnTicket EntitySpawnTicket: ticket delivered by the bus
-- @param entityList table: spawned entity ids (includes prefab ContainerEntity first)
function PlayerController:OnClassVisualSpawn(expectedTicketId, spawnTicket, entityList)
    if self.visualTicketId ~= expectedTicketId then
        return
    end
    if spawnTicket ~= nil and spawnTicket.GetId ~= nil and spawnTicket:GetId() ~= expectedTicketId then
        return
    end

    if self.visualSpawnHandler ~= nil then
        self.visualSpawnHandler:Disconnect()
        self.visualSpawnHandler = nil
    end
    self.visualSpawnListener = nil
    self.visualTicketId = nil

    if not self.active or self.visualMediator == nil then
        if self.visualMediator ~= nil and self.visualTicket ~= nil then
            self.visualMediator:Despawn(self.visualTicket)
        end
        self.visualTicket = nil
        return
    end

    local rootEntity, usedFallback = SpawnableAsset.ResolveRootEntity(entityList)
    if not isValidEntity(rootEntity) then
        self:WarnOnce("ClassPrefabRoot." .. tostring(self.classId),
            "PlayerController: class visual prefab produced no valid root entity; keeping ModelEntity")
        if self.visualTicket ~= nil then
            self.visualMediator:Despawn(self.visualTicket)
        end
        self.visualTicket = nil
        return
    end
    if usedFallback then
        self:WarnOnce("ClassPrefabRootFallback",
            "PlayerController: resolving class visual root without TransformBus parent hierarchy")
    end

    local oldModel = self.defaultModelEntity
    if isValidEntity(oldModel) and tostring(oldModel) ~= tostring(rootEntity) then
        if GameEntityContextRequestBus ~= nil and GameEntityContextRequestBus.Broadcast ~= nil
            and GameEntityContextRequestBus.Broadcast.DeactivateGameEntity ~= nil then
            GameEntityContextRequestBus.Broadcast.DeactivateGameEntity(oldModel)
        else
            self:WarnOnce("ClassPrefabDeactivate",
                "PlayerController: GameEntityContextRequestBus.DeactivateGameEntity is unavailable; keeping default ModelEntity active")
        end
    end

    self.modelEntity = rootEntity
    if self.step ~= nil then
        self:SetWalking(true)
    end
end

--- Sends one PlayerEvents method addressed to GameDirectorEntity.
-- Checks bus and method existence first; warns once per missing method.
-- @param methodName string: method name in PlayerEvents
-- @param ... any: arguments matching the PlayerEvents method signature
-- @return boolean: true when the event was sent
function PlayerController:SendPlayerEvent(methodName, ...)
    if not self.directorMode or self.gameDirectorEntity == nil
        or not self.gameDirectorEntity:IsValid() then
        return false
    end
    if PlayerEvents == nil or PlayerEvents.Event == nil or PlayerEvents.Event[methodName] == nil then
        self:WarnOnce("PlayerEvents." .. methodName,
            "PlayerController: PlayerEvents." .. methodName .. " is missing; check PlayerEvents.scriptevents")
        return false
    end
    PlayerEvents.Event[methodName](self.gameDirectorEntity, ...)
    return true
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
        -- @return nil
        OnPressed = function(listener, value)
            controller:TryEnterMap()
        end,
    })

    for _, direction in ipairs(DIRECTION_EVENTS) do
        connect(direction, {
            --- One step per key press; holding the key does not repeat.
            -- @param listener table: this listener (unused)
            -- @param value number: input value (unused)
            -- @return nil
            OnPressed = function(listener, value)
                controller:TryStep(direction)
            end,
        })
    end

    for eventName, field in pairs(AXIS_EVENTS) do
        --- Caches the new axis value.
        -- @param listener table: this listener (unused)
        -- @param value number: axis value
        -- @return nil
        local function update(listener, value)
            controller:SetStickAxis(field, value)
        end

        connect(eventName, {
            OnPressed = update,
            OnHeld = update,
            --- Clears the axis when it goes back inside the binding dead zone.
            -- @param listener table: this listener (unused)
            -- @param value number: input value (unused)
            -- @return nil
            OnReleased = function(listener, value)
                controller:SetStickAxis(field, 0.0)
            end,
        })
    end

    connect("ToggleSelector", {
        --- Cycles the selected living enemy target (purely local selection).
        -- @param listener table: this listener (unused)
        -- @param value number: input value (unused)
        -- @return nil
        OnPressed = function(listener, value)
            controller:ToggleTargetSelector()
        end,
    })

    connect("Attack", {
        --- Requests a basic attack on the selected living enemy target.
        -- @param listener table: this listener (unused)
        -- @param value number: input value (unused)
        -- @return nil
        OnPressed = function(listener, value)
            controller:BasicAttack(nil)
        end,
    })

    connect("NextAbility", {
        --- Selects the next ability in the hotbar (purely local selection).
        -- @param listener table: this listener (unused)
        -- @param value number: input value (unused)
        -- @return nil
        OnPressed = function(listener, value)
            controller:NextAbility()
        end,
    })

    connect("CastAbility", {
        --- Requests casting the currently selected ability.
        -- @param listener table: this listener (unused)
        -- @param value number: input value (unused)
        -- @return nil
        OnPressed = function(listener, value)
            controller:CastAbility()
        end,
    })

    connect("EndTurn", {
        --- Requests ending the player's turn.
        -- @param listener table: this listener (unused)
        -- @param value number: input value (unused)
        -- @return nil
        OnPressed = function(listener, value)
            controller:EndTurn()
        end,
    })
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

--- Starts the visual step interpolation towards targetCell (rotation + walk flag).
-- @param targetCell table: destination map cell with col, row and elevation
function PlayerController:StartVisualStep(targetCell)
    local fromX, fromY, fromZ = standingPosition(self.cell)
    local toX, toY, toZ = standingPosition(targetCell)

    -- Face the destination: Z rotation that brings local +Y onto the step vector.
    local yaw = atan2(fromX - toX, toY - fromY) + self.modelYawOffset
    TransformBus.Event.SetWorldRotation(self.entityId, Vector3(0.0, 0.0, yaw))

    self.step = {
        target = targetCell,
        fromX = fromX, fromY = fromY, fromZ = fromZ,
        toX = toX, toY = toY, toZ = toZ,
        elapsed = 0.0,
    }
    self:SetWalking(true)
    self:RefreshTick()
end

--- Requests a step in a direction: via GameDirector in bus mode, or locally in fallback.
-- In director mode awaitingMove is set BEFORE emitting MoveRequest so synchronous
-- replies from GameDirector (ActionRejected or ActorStepped) are not overwritten.
-- @param direction string: "NWest", "North", "NEast", "SWest", "South" or "SEast"
-- @return boolean: true when the step started (or request was sent)
function PlayerController:TryStep(direction)
    if self.step ~= nil or self.awaitingMove or self.isDead or self.cell == nil then
        return false
    end

    if self.directorMode then
        self.awaitingMove = true
        local sent = self:SendPlayerEvent("MoveRequest", direction)
        if not sent then
            self.awaitingMove = false
        end
        return sent
    end

    local target = HexMovement.ValidateStep(self.map, self.cell.col, self.cell.row, direction)
    if target == nil then
        return false
    end

    self:StartVisualStep(target)
    return true
end

--- Travels to the neighbor map if the player is idle on an exit tile.
-- The map spawner rebuilds the visible map and this component rebuilds its
-- private copy of the same map. In director mode, notifies GameDirector with
-- MapEntered once MapEvents.LoadMap has succeeded.
-- @return boolean: true when the map changed
function PlayerController:TryEnterMap()
    if self.step ~= nil or self.awaitingMove or self.isDead
        or self.cell == nil or self.cell.exit == nil then
        return false
    end

    if MapEvents == nil or MapEvents.Broadcast == nil or MapEvents.Broadcast.LoadMap == nil then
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
    self.mapX = mapX
    self.mapY = mapY
    local col, row = RectMapGenerator.ArrivalPosition(self.map, exit)
    self:PlaceOnCell(col, row)

    if self.directorMode and self.cell ~= nil then
        self:SendPlayerEvent("MapEntered", mapX, mapY, self.cell.col, self.cell.row)
    end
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
        self.awaitingMove = false
        self:SetWalking(false)
    end
end

--- Sets the walk parameter of the model's AnimGraph.
-- @param walking boolean: true to walk, false to return to idle
function PlayerController:SetWalking(walking)
    if self.modelEntity ~= nil and AnimGraphComponentRequestBus ~= nil
        and AnimGraphComponentRequestBus.Event ~= nil
        and AnimGraphComponentRequestBus.Event.SetNamedParameterBool ~= nil then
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

--- Resets enemy target caches (called on player BindActor, before ActorRegistered list).
function PlayerController:ResetEnemyTracking()
    self.enemyCells = {}
    self.enemyEntities = {}
    self.enemyAlive = {}
    self.enemyOrder = {}
    self.selectedTargetIndex = 1
end

--- Returns true when a turn-consuming combat command can be sent right now.
-- @return boolean: true when idle, alive, in director mode and on a cell
function PlayerController:CanSendCombatCommand()
    return self.directorMode == true and not self.isDead and not self.awaitingMove
        and self.step == nil and self.cell ~= nil
end

--- ActorEvents handler: binds the player actor and snaps its map position.
-- @param actorId number: player actor id
-- @param isPlayer boolean: true for the player
-- @param col number: player column
-- @param row number: player row
-- @param mapX number: world map column
-- @param mapY number: world map row
function PlayerController:OnBindActor(actorId, isPlayer, col, row, mapX, mapY)
    if not isPlayer and (self.actorId == nil or actorId ~= self.actorId) then
        return
    end

    self.actorId = actorId
    self.mapX = mapX or 0
    self.mapY = mapY or 0
    self.map = RectMapGenerator.Generate(MapConfig, Decorations, self.mapX, self.mapY)

    if self.step ~= nil then
        self.step = nil
        self:SetWalking(false)
    end
    self.awaitingMove = false
    self.isDead = false
    self:PlaceOnCell(col or 0, row or 0)
    self:RefreshTick()
    self:ResetEnemyTracking()
end

--- ActorEvents handler: handles the player's own step confirmation or caches NPC positions.
-- @param actorId number: actor that moved
-- @param col number: destination column
-- @param row number: destination row
function PlayerController:OnActorStepped(actorId, col, row)
    if self.actorId ~= nil and actorId == self.actorId then
        self.awaitingMove = false
        if self.map == nil then
            return
        end
        local targetCell = RectMapGenerator.GetCell(self.map, col, row)
        if targetCell == nil then
            targetCell = HexMovement.FindStartCell(self.map, col, row)
        end
        if targetCell == nil then
            return
        end
        if self.cell == nil then
            self.cell = targetCell
        else
            self:StartVisualStep(targetCell)
        end
        return
    end

    local pos = self.enemyCells[actorId]
    if pos ~= nil then
        pos.col = col
        pos.row = row
    else
        self.enemyCells[actorId] = { col = col, row = row }
    end
end

--- ActorEvents handler: stores the latest player stats snapshot.
-- @param actorId number: actor id the stats belong to
-- @param hp number: current health points
-- @param maxHp number: maximum health points
-- @param energy number: current energy
-- @param maxEnergy number: maximum energy
-- @param level number: character level
-- @param xp number: accumulated experience
-- @param attributePoints number: unspent attribute points
-- @param abilityPoints number: unspent ability points
function PlayerController:OnActorStats(actorId, hp, maxHp, energy, maxEnergy, level, xp, attributePoints, abilityPoints)
    if self.actorId ~= nil and actorId ~= self.actorId then
        return
    end
    self.playerStats = {
        hp = hp,
        maxHp = maxHp,
        energy = energy,
        maxEnergy = maxEnergy,
        level = level,
        xp = xp,
        attributePoints = attributePoints,
        abilityPoints = abilityPoints,
    }
end

--- ActorEvents handler: records damage and mirrors player HP into playerStats.
-- @param actorId number: damaged actor id
-- @param amount number: HP lost
-- @param hpLeft number: HP remaining
-- @param damageType string: damage type id
function PlayerController:OnActorDamaged(actorId, amount, hpLeft, damageType)
    self.lastDamage = { actorId = actorId, amount = amount, hpLeft = hpLeft, damageType = damageType }
    if self.actorId ~= nil and actorId == self.actorId and self.playerStats ~= nil then
        self.playerStats.hp = hpLeft
        Debug.Log("Hp: "..hpLeft)
        local percent = self.playerStats.hp/self.playerStats.maxHp
        GameUIEvent.Broadcast.UpdatePlayerHPBar(percent)
    end
end

--- ActorEvents handler: marks the player dead (clearing awaitingMove) or drops a dead NPC from targets.
-- @param actorId number: dead actor id
function PlayerController:OnActorDied(actorId)
    if self.actorId ~= nil and actorId == self.actorId then
        self.isDead = true
        self.awaitingMove = false
        return
    end

    self.enemyAlive[actorId] = false
    self.enemyEntities[actorId] = nil
    self.enemyCells[actorId] = nil
    for index = 1, #self.enemyOrder do
        if self.enemyOrder[index] == actorId then
            table.remove(self.enemyOrder, index)
            break
        end
    end
    if self.selectedTargetIndex > #self.enemyOrder then
        self.selectedTargetIndex = math.max(1, #self.enemyOrder)
    end
end

--- ActorEvents handler: tracks phase and turn number; re-arms actions on player turns.
-- @param actorId number: actor starting its turn
-- @param turnNumber number: round number
-- @param isPlayerTurn boolean: true when the player's turn starts
function PlayerController:OnTurnStarted(actorId, turnNumber, isPlayerTurn)
    self.turnNumber = turnNumber
    self.isPlayerTurn = isPlayerTurn
    if isPlayerTurn then
        self.awaitingMove = false
        self.isDead = false
    end
end

--- ActorEvents handler: clears awaitingMove on any rejected action and stores the reason.
-- @param reason string: rejection reason
function PlayerController:OnActionRejected(reason)
    self.awaitingMove = false
    self.lastRejectionReason = reason
end

--- ActorEvents handler: registers an NPC entity and keeps enemyOrder sorted ascending by actorId.
-- Idempotent: repeated registrations update entity/cell without duplicating enemyOrder.
-- @param actorId number: NPC actor id
-- @param entity EntityId: NPC root entity id
-- @param isEnemy boolean: true for enemy NPCs
-- @param col number: NPC column
-- @param row number: NPC row
function PlayerController:OnActorRegistered(actorId, entity, isEnemy, col, row)
    if type(actorId) ~= "number" or isEnemy == false then
        return
    end

    if self.enemyAlive[actorId] ~= true then
        local insertIndex = #self.enemyOrder + 1
        for index = 1, #self.enemyOrder do
            if self.enemyOrder[index] > actorId then
                insertIndex = index
                break
            end
        end
        table.insert(self.enemyOrder, insertIndex, actorId)
        self.enemyAlive[actorId] = true
    end

    self.enemyEntities[actorId] = entity
    local pos = self.enemyCells[actorId]
    if pos ~= nil then
        pos.col = col
        pos.row = row
    else
        self.enemyCells[actorId] = { col = col, row = row }
    end
end

--- Cycles the selected enemy target among living registered enemies.
-- @return boolean: true when at least one living enemy target exists
function PlayerController:ToggleTargetSelector()
    local count = self.enemyOrder ~= nil and #self.enemyOrder or 0
    if count == 0 then
        self.selectedTargetIndex = 0
        return false
    end
    if self.selectedTargetIndex < 1 or self.selectedTargetIndex >= count then
        self.selectedTargetIndex = 1
    else
        self.selectedTargetIndex = self.selectedTargetIndex + 1
    end
    return true
end

--- Returns the currently selected living enemy actor id, or nil if none exist.
-- @return number or nil: selected actor id
function PlayerController:GetSelectedTargetActorId()
    local count = self.enemyOrder ~= nil and #self.enemyOrder or 0
    if count == 0 then
        return nil
    end
    if self.selectedTargetIndex < 1 then
        self.selectedTargetIndex = 1
    elseif self.selectedTargetIndex > count then
        self.selectedTargetIndex = count
    end
    return self.enemyOrder[self.selectedTargetIndex]
end

--- Returns the currently selected living enemy EntityId, or nil.
-- @return EntityId or nil: selected enemy entity
function PlayerController:GetSelectedTargetEntity()
    local actorId = self:GetSelectedTargetActorId()
    if actorId == nil then
        return nil
    end
    return self.enemyEntities[actorId]
end

--- Computes the target grid cell for location-targeted abilities.
-- Uses the selected enemy's cell when available; otherwise the first walkable neighbor.
-- @return number, number: target col and row (nil if player cell is missing)
function PlayerController:GetSelectedTargetCell()
    local actorId = self:GetSelectedTargetActorId()
    if actorId ~= nil and self.enemyCells[actorId] ~= nil then
        local pos = self.enemyCells[actorId]
        return pos.col, pos.row
    end
    if self.cell == nil then
        return nil, nil
    end
    for _, direction in ipairs(DIRECTION_EVENTS) do
        local cell = HexMovement.ValidateStep(self.map, self.cell.col, self.cell.row, direction)
        if cell ~= nil then
            return cell.col, cell.row
        end
    end
    return self.cell.col, self.cell.row
end

--- Requests a basic attack on targetEntity (or the selected enemy when omitted).
-- @param targetEntity EntityId or nil: optional explicit target entity
-- @return boolean: true when the request was sent
function PlayerController:BasicAttack(targetEntity)
    if not self:CanSendCombatCommand() then
        return false
    end
    local entity = targetEntity or self:GetSelectedTargetEntity()
    if entity == nil or not entity:IsValid() then
        return false
    end
    return self:SendPlayerEvent("BasicAttackRequest", entity)
end

--- Cycles the selected ability index in the hotbar (wraps around; purely local).
-- @return boolean: true when the hotbar is non-empty
function PlayerController:NextAbility()
    local count = self.abilityBar ~= nil and #self.abilityBar or 0
    if count == 0 then
        self.selectedAbilityIndex = 0
        return false
    end
    if self.selectedAbilityIndex < 1 or self.selectedAbilityIndex >= count then
        self.selectedAbilityIndex = 1
    else
        self.selectedAbilityIndex = self.selectedAbilityIndex + 1
    end
    return true
end

--- Returns the ability id currently selected in the hotbar, or nil.
-- @return string or nil: ability id
function PlayerController:GetSelectedAbilityId()
    if self.abilityBar == nil or self.selectedAbilityIndex < 1 or self.selectedAbilityIndex > #self.abilityBar then
        return nil
    end
    return self.abilityBar[self.selectedAbilityIndex]
end

--- Requests casting the currently selected ability according to its targetType.
-- "self" -> AbilityOnActorRequest on self.entityId; "target" -> AbilityOnActorRequest on
-- the selected enemy entity; "location" -> AbilityOnCellRequest on the target cell.
-- @return boolean: true when the request was sent
function PlayerController:CastAbility()
    if not self:CanSendCombatCommand() then
        return false
    end
    local abilityId = self:GetSelectedAbilityId()
    if abilityId == nil then
        return false
    end
    local def = Abilities[abilityId]
    if def == nil then
        return false
    end

    local targetType = def.targetType
    if targetType == "self" then
        return self:SendPlayerEvent("AbilityOnActorRequest", abilityId, self.entityId)
    elseif targetType == "target" then
        local targetEntity = self:GetSelectedTargetEntity()
        if targetEntity == nil or not targetEntity:IsValid() then
            return false
        end
        return self:SendPlayerEvent("AbilityOnActorRequest", abilityId, targetEntity)
    end

    local col, row = self:GetSelectedTargetCell()
    if col == nil or row == nil then
        return false
    end
    return self:SendPlayerEvent("AbilityOnCellRequest", abilityId, col, row)
end

--- Requests ending the player's turn.
-- @return boolean: true when the request was sent
function PlayerController:EndTurn()
    if not self:CanSendCombatCommand() then
        return false
    end
    return self:SendPlayerEvent("EndTurnRequest")
end

--- Requests spending one attribute point on a lowercase attribute key (free action).
-- @param attributeKey string: "strength", "dexterity", "intelligence" or "constitution"
-- @return boolean: true when the request was sent
function PlayerController:SpendAttribute(attributeKey)
    if not self.directorMode or self.isDead then
        return false
    end
    return self:SendPlayerEvent("SpendAttributeRequest", attributeKey)
end

--- Requests spending ability points to unlock or improve an ability (free action).
-- @param abilityId string: ability id from the player's class
-- @return boolean: true when the request was sent
function PlayerController:SpendAbility(abilityId)
    if not self.directorMode or self.isDead then
        return false
    end
    return self:SendPlayerEvent("SpendAbilityRequest", abilityId)
end

--- Send an inventory command against the latest snapshot.
-- @param action string: equip, unequip, use, throw, drop or ammo
-- @param index number: one-based inventory position, optional for unequip
-- @param slot string: optional equipment slot
-- @param count number: optional quantity to drop
-- @param col number: column for thrown items
-- @param row number: row for thrown items
-- @return boolean: whether the command was sent
function PlayerController:InventoryAction(action, index, slot, count, col, row)
    if not self.inventory or not self:CanSendCombatCommand() then
        return false
    end
    if action == "throw" and (col == nil or row == nil) then
        return false
    end
    return self:SendPlayerEvent("InventoryRequest", self.inventory.revision, action,
        index or 0, slot or "", count or 0, col or 0, row or 0)
end

return PlayerController
