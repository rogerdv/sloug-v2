-- Turn-based game director: owns the pure simulation state (TurnSimulator),
-- spawns NPC prefabs and coordinates actors through ScriptEvents buses.
--
-- Buses (both must have Address Type = Entity Id in the Asset Editor):
--   PlayerEvents (connected on this GameDirector entity): requests sent by PlayerController.
--   ActorEvents  (sent to each actor's entity id, or to PlayerEntity for player UI):
--     BindActor, ActorStepped, ActorDamaged, ActorDied, ActorRegistered,
--     ActorStats, TurnStarted, ActionRejected.
--
-- The component never talks to other components directly: actors are bound to
-- their runtime-spawned root entity through BindActor and player-facing updates
-- are sent to PlayerEntity. Map travel is delegated to MapSpawner by
-- PlayerController (MapEvents.LoadMap); once the new map is loaded, PlayerController
-- sends MapEntered so this component rebuilds the simulation on the new map
-- while preserving player progression.

local MapConfig = require("Assets.Scripts.Globals.MapConfig")
local SpawnableAsset = require("Assets.Scripts.Globals.SpawnableAsset")
local Decorations = require("Assets.Scripts.data.Decorations")
local Classes = require("Assets.Scripts.data.Classes")
local NpcTypes = require("Assets.Scripts.data.NpcTypes")
local GridCoordinates = require("Assets.Scripts.Utils.GridCoordinates")
local RectMapGenerator = require("Assets.Scripts.sim.RectMapGenerator")
local HexMovement = require("Assets.Scripts.sim.HexMovement")
local CharacterStats = require("Assets.Scripts.sim.CharacterStats")
local ItemSystem = require("Assets.Scripts.sim.ItemSystem")
local Inventory = require("Assets.Scripts.sim.Inventory")
local Items = require("Assets.Scripts.data.Items")
local TurnSimulator = require("Assets.Scripts.sim.TurnSimulator")

local GameDirector = {
    Properties = {
        PlayerEntity = {
            default = EntityId(),
            description = "Player entity with PlayerController; receives BindActor, ActorStats and player-facing events",
        },
        PlayerClassId = {
            default = "mage",
            description = "Player class id from data/Classes.lua (player has a class, NPCs have an npcType)",
        },
        PlayerEventsAsset = {
            default = ScriptEventsAssetRef(),
            description = "PlayerEvents.scriptevents asset, used to receive action requests from the player",
        },
        ActorEventsAsset = {
            default = ScriptEventsAssetRef(),
            description = "ActorEvents.scriptevents asset, used to notify spawned actors and the player",
        },
        SpikyPrefab = {
            default = SpawnableScriptAssetRef(),
            description = "NPC prefab spawned for npcType 'spiky'",
        },
        MindkickerPrefab = {
            default = SpawnableScriptAssetRef(),
            description = "NPC prefab spawned for npcType 'mindkicker'",
        },
        GolemPrefab = {
            default = SpawnableScriptAssetRef(),
            description = "NPC prefab spawned for npcType 'mech_golem'",
        },
        SpikyCount = {
            default = 4,
            description = "Spiky selection weight per wave (both weights zero disables waves)",
        },
        MindkickerCount = {
            default = 2,
            description = "Mindkicker selection weight per wave",
        },
        GolemCount = {
            default = 2,
            description = "Golem selection weight per wave",
        },
        MinSpawnDistance = {
            default = 5,
            description = "Preferred minimum hex distance from the player for every wave",
        },
        Seed = {
            default = 12345,
            description = "Deterministic seed for NPC placement and combat RNG streams",
        },
    },
}

--- World position where an actor stands on a cell (top face of the tile).
-- @param cell table: map cell with col, row and elevation
-- @return number, number, number: world x, y, z
local function standingPosition(cell)
    local x, y, z = GridCoordinates.ToWorld(cell.col, cell.row, cell.elevation,
        MapConfig.TILE_SIZE, MapConfig.HEIGHT_STEP)
    return x, y, z + MapConfig.TILE_TOP
end

--- Checks that a value is a valid O3DE EntityId.
-- @param entity EntityId or nil: candidate entity id
-- @return boolean: true when non-nil and IsValid() is true
local function isValidEntity(entity)
    if entity == nil then
        return false
    end
    return entity:IsValid()
end

--- Reads a field from an event using fallback when nil.
-- @param value any: primary value
-- @param fallback any: value used when primary is nil
-- @return any: value or fallback
local function orDefault(value, fallback)
    if value ~= nil then
        return value
    end
    return fallback
end

--- Deep-copies a pure data table (no O3DE objects, keys and values of plain types).
-- @param value any: table or scalar value to copy
-- @return any: independent copy of value
local function deepCopy(value)
    if type(value) ~= "table" then
        return value
    end
    local copy = {}
    for key, item in pairs(value) do
        copy[key] = deepCopy(item)
    end
    return copy
end

--- Copies persistent player progression from the previous map state into the new one.
-- Preserves learned abilities, level, unspent points, spent attribute bonuses, XP and
-- ammo; recomputes derived stats and keeps HP/energy within their new maximums.
-- Temporary combat statuses, barriers and turn flags stay reset on the new map.
-- @param prevPlayer table or nil: player character table from the previous map state
-- @param newPlayer table or nil: player character table in the new map state
-- @return nil
local function carryOverPlayerProgression(prevPlayer, newPlayer)
    if prevPlayer == nil or newPlayer == nil or prevPlayer.sheet == nil then
        return
    end
    newPlayer.sheet = deepCopy(prevPlayer.sheet)
    newPlayer.baseAttributes = deepCopy(prevPlayer.baseAttributes)
    newPlayer.xp = math.max(0, prevPlayer.xp or 0)
    newPlayer.ammo = math.max(0, prevPlayer.ammo or 0)
    -- Preserve inventory, equipment and default weapon across map transitions.
    ItemSystem.CopyItemsBetweenCharacters(prevPlayer, newPlayer)
    ItemSystem.RefreshCharacter(newPlayer)
    if prevPlayer.alive ~= false then
        newPlayer.alive = true
        newPlayer.hp = math.max(1, math.min(prevPlayer.hp or newPlayer.derived.maxHp, newPlayer.derived.maxHp))
        newPlayer.energy = math.max(0, math.min(prevPlayer.energy or newPlayer.derived.maxEnergy, newPlayer.derived.maxEnergy))
    end
end

--- Logs a warning once per key during the lifetime of this component activation.
-- @param key string: unique key identifying the warning
-- @param message string: warning text
function GameDirector:WarnOnce(key, message)
    if self.warningsIssued == nil then
        self.warningsIssued = {}
    end
    if not self.warningsIssued[key] then
        self.warningsIssued[key] = true
        Debug.Warning(false, message)
    end
end

--- Sends one ActorEvents method to a target entity if bus, method and entity are valid.
-- Missing methods are reported once (never skipped silently) and degrade cleanly.
-- @param methodName string: method name in ActorEvents
-- @param targetEntity EntityId: destination entity address of the ScriptEvent bus
-- @param ... any: method arguments matching the ScriptEvent definition
-- @return boolean: true when the event was sent
function GameDirector:SendActorEvent(methodName, targetEntity, ...)
    if not isValidEntity(targetEntity) then
        return false
    end
    if ActorEvents == nil or ActorEvents.Event == nil or ActorEvents.Event[methodName] == nil then
        self:WarnOnce("ActorEvents." .. methodName,
            "GameDirector: ActorEvents." .. methodName .. " is not available; check ActorEventsAsset and the .scriptevents methods")
        return false
    end
    ActorEvents.Event[methodName](targetEntity, ...)
    return true
end

--- Returns true when the simulation is running and can accept player requests.
-- @return boolean: true when active with a valid state
function GameDirector:CanHandleRequests()
    return self.active == true and self.state ~= nil and isValidEntity(self.playerEntity)
end

--- Reads the properties and starts the simulation, NPC spawns and bus connections.
function GameDirector:OnActivate()
    self.active = false
    self.state = nil
    self.playerEventsHandler = nil
    self.playerEventsHandlerTable = nil
    self.syncTickHandler = nil
    self.warningsIssued = {}
    self.spawnHandlers = {} -- ticketId -> { handler, ticket, actorId, generation }
    self.npcTickets = {} -- actorId -> EntitySpawnTicket (spawned NPCs)
    self.resolvedNpcPrefabs = {} -- npcType -> SpawnableScriptAssetRef resolved from NpcTypes prefab paths
    self.actorIdToEntity = {}
    self.entityToActorId = {}
    self.mapX = 0
    self.mapY = 0
    self.mapGeneration = 0

    self.playerEntity = self.Properties.PlayerEntity
    self.playerClassId = self.Properties.PlayerClassId
    if Classes[self.playerClassId] == nil then
        self:WarnOnce("PlayerClassId",
            "GameDirector: unknown PlayerClassId '" .. tostring(self.playerClassId) .. "'; falling back to 'mage'")
        self.playerClassId = "mage"
    end

    self.spikyPrefab = self.Properties.SpikyPrefab
    self.mindkickerPrefab = self.Properties.MindkickerPrefab
    self.golemPrefab = self.Properties.GolemPrefab
    self.spikyCount = math.max(0, math.floor(orDefault(self.Properties.SpikyCount, 4)))
    self.mindkickerCount = math.max(0, math.floor(orDefault(self.Properties.MindkickerCount, 2)))
    self.GolemCount = math.max(0, math.floor(orDefault(self.Properties.GolemCount, 2)))
    self.minSpawnDistance = math.max(0, orDefault(self.Properties.MinSpawnDistance, TurnSimulator.DEFAULT_MIN_SPAWN_DISTANCE))
    self.seed = orDefault(self.Properties.Seed, MapConfig.MAP_SEED)

    self.mediator = SpawnableScriptMediator()

    if not isValidEntity(self.playerEntity) then
        self:WarnOnce("PlayerEntity", "GameDirector: PlayerEntity is missing or invalid; component stays inactive")
        return
    end
    if PlayerEvents == nil or PlayerEvents.Connect == nil then
        self:WarnOnce("PlayerEventsMissing",
            "GameDirector: PlayerEvents is not registered; create PlayerEvents.scriptevents and set PlayerEventsAsset")
        return
    end
    if ActorEvents == nil or ActorEvents.Event == nil then
        self:WarnOnce("ActorEventsMissing",
            "GameDirector: ActorEvents is not registered; create ActorEvents.scriptevents and set ActorEventsAsset")
        return
    end

    local controller = self
    self.playerEventsHandlerTable = {
        --- Receives a player move request from PlayerEvents.
        -- @param handler table: handler table (unused)
        -- @param direction string: direction id ("North", "South", "NWest", "SWest", "NEast", "SEast")
        -- @return nil
        MoveRequest = function(handler, direction)
            return controller:OnMoveRequest(direction)
        end,
        --- Receives a basic attack request from PlayerEvents.
        -- @param handler table: handler table (unused)
        -- @param targetEntity EntityId: target enemy entity
        -- @return nil
        BasicAttackRequest = function(handler, targetEntity)
            return controller:OnBasicAttackRequest(targetEntity)
        end,
        --- Receives an ability cast on an actor from PlayerEvents.
        -- @param handler table: handler table (unused)
        -- @param abilityId string: ability id in data/Abilities.lua
        -- @param targetEntity EntityId: target actor entity
        -- @return nil
        AbilityOnActorRequest = function(handler, abilityId, targetEntity)
            return controller:OnAbilityOnActorRequest(abilityId, targetEntity)
        end,
        --- Receives an ability cast on a cell from PlayerEvents.
        -- @param handler table: handler table (unused)
        -- @param abilityId string: ability id in data/Abilities.lua
        -- @param col number: target column
        -- @param row number: target row
        -- @return nil
        AbilityOnCellRequest = function(handler, abilityId, col, row)
            return controller:OnAbilityOnCellRequest(abilityId, col, row)
        end,
        --- Receives an attribute point spend request from PlayerEvents.
        -- @param handler table: handler table (unused)
        -- @param attributeKey string: lowercase attribute key
        -- @return nil
        SpendAttributeRequest = function(handler, attributeKey)
            return controller:OnSpendAttributeRequest(attributeKey)
        end,
        --- Receives an ability point spend request from PlayerEvents.
        -- @param handler table: handler table (unused)
        -- @param abilityId string: ability id to unlock or improve
        -- @return nil
        SpendAbilityRequest = function(handler, abilityId)
            return controller:OnSpendAbilityRequest(abilityId)
        end,
        --- Handle an inventory action from the player.
        -- @param handler table: bus handler (unused)
        -- @param revision number: inventory snapshot version
        -- @param action string: equip, unequip, use, throw, drop or ammo
        -- @param index number: inventory position
        -- @param slot string: equipment slot or empty for automatic selection
        -- @param count number: drop quantity, zero for the entire stack
        -- @param col number: target column
        -- @param row number: target row
        InventoryRequest = function(handler, revision, action, index, slot, count, col, row)
            return controller:OnInventoryRequest(revision, action, index, slot, count, col, row)
        end,
        --- Receives an end-turn request from PlayerEvents.
        -- @param handler table: handler table (unused)
        -- @return nil
        EndTurnRequest = function(handler)
            return controller:OnEndTurnRequest()
        end,
        --- Receives a map travel notification from PlayerEvents.
        -- @param handler table: handler table (unused)
        -- @param mapX number: new world map column
        -- @param mapY number: new world map row
        -- @param col number: player arrival column
        -- @param row number: player arrival row
        -- @return nil
        MapEntered = function(handler, mapX, mapY, col, row)
            return controller:MapEntered(mapX, mapY, col, row)
        end,
    }
    self.playerEventsHandler = PlayerEvents.Connect(self.playerEventsHandlerTable, self.entityId)

    self.active = true
    self:CreateSimulationState(0, 0)
    self:SpawnNpcs()
    self:SyncPlayerView()

    -- Re-sync once on the first tick so a PlayerController activated after this
    -- component still receives its BindActor / stats / turn state. The tick is
    -- disconnected immediately on that first call.
    self.syncTickHandler = TickBus.Connect(self)
end

--- Disconnects all bus handlers and despawns every NPC ticket owned by this component.
function GameDirector:OnDeactivate()
    self.active = false

    if self.playerEventsHandler ~= nil then
        self.playerEventsHandler:Disconnect()
        self.playerEventsHandler = nil
    end
    self.playerEventsHandlerTable = nil

    if self.syncTickHandler ~= nil then
        self.syncTickHandler:Disconnect()
        self.syncTickHandler = nil
    end

    self:DespawnAllTickets()
    self.mediator = nil
    self.state = nil
    self.playerEntity = nil
    self.actorIdToEntity = nil
    self.entityToActorId = nil
    self.resolvedNpcPrefabs = nil
    self.warningsIssued = nil
end

--- Runs the one-shot deferred sync tick and disconnects it immediately.
-- @param dt number: elapsed time in seconds (unused)
-- @param time ScriptTimePoint: current time (unused)
function GameDirector:OnTick(dt, time)
    if self.syncTickHandler ~= nil then
        self.syncTickHandler:Disconnect()
        self.syncTickHandler = nil
        if self.active and self.state ~= nil then
            self:SyncPlayerView()
        end
    end
end

--- Creates a fresh deterministic simulation state for (mapX, mapY) and binds the player mapping.
-- @param mapX number: world map column
-- @param mapY number: world map row
-- @param col number|nil: column where the player appears (map center when omitted)
-- @param row number|nil: row where the player appears
function GameDirector:CreateSimulationState(mapX, mapY, col, row)
    local playerStart = nil
    if type(col) == "number" and type(row) == "number" then
        playerStart = { col = col, row = row }
    end
    local roster = {
        { npcType = "spiky", count = self.spikyCount },
        { npcType = "mindkicker", count = self.mindkickerCount },
        { npcType = "mech_golem", count = self.GolemCount },
    }
    self.mapX = mapX
    self.mapY = mapY
    self.mapGeneration = self.mapGeneration + 1
    self.state = TurnSimulator.CreateState({
        playerClass = self.playerClassId,
        seed = self.seed,
        map = RectMapGenerator.Generate(MapConfig, Decorations, mapX, mapY),
        roster = roster,
        waves = true,
        playerStart = playerStart,
        minSpawnDistance = self.minSpawnDistance,
    })
    self.actorIdToEntity = {}
    self.entityToActorId = {}
    self:RegisterPlayerMapping()
end

--- Registers the player entity in both lookup tables (actorId <-> entity).
function GameDirector:RegisterPlayerMapping()
    if self.state == nil then
        return
    end
    self.actorIdToEntity[self.state.playerId] = self.playerEntity
    self.entityToActorId[tostring(self.playerEntity)] = self.state.playerId
end

--- Sends BindActor to the player and to every spawned NPC, then stats and turn state.
-- Order matters: BindActor (self) first so PlayerController clears stale enemy
-- tracking, then ActorRegistered for each NPC already bound to an entity.
function GameDirector:SyncPlayerView()
    if not self:CanHandleRequests() then
        return
    end
    local player = self.state.actors[self.state.playerId]
    if player == nil then
        return
    end

    self:SendActorEvent("BindActor", self.playerEntity, player.id, true,
        player.col, player.row, self.mapX, self.mapY)

    for _, actorId in ipairs(self.state.actorOrder) do
        local npc = self.state.actors[actorId]
        local npcEntity = self.actorIdToEntity[actorId]
        if npc ~= nil and not npc.isPlayer and npc.alive and isValidEntity(npcEntity) then
            self:SendActorEvent("ActorRegistered", self.playerEntity, npc.id, npcEntity,
                true, npc.col, npc.row)
        end
    end

    self:SendPlayerStats()
    if not self.state.gameOver and self.state.phase == "player" then
        self:SendActorEvent("TurnStarted", self.playerEntity, self.state.playerId,
            self.state.turnNumber, true)
    end
end

--- Sends the player's current resources and progression points to PlayerEntity.
function GameDirector:SendPlayerStats()
    if self.state == nil then
        return
    end
    local player = self.state.actors[self.state.playerId]
    if player == nil then
        return
    end
    local derived = player.derived or {}
    local sheet = player.sheet or {}
    self:SendActorEvent("ActorStats", self.playerEntity, player.id,
        orDefault(player.hp, 0), orDefault(derived.maxHp, 0),
        orDefault(player.energy, 0), orDefault(derived.maxEnergy, 0),
        orDefault(sheet.level, 1), orDefault(player.xp, 0),
        orDefault(sheet.attributePoints, 0), orDefault(sheet.abilityPoints, 0))
    self:SendInventory(player)
end

--- Send a fresh snapshot using only primitive fields. An index belongs to one revision.
-- @param player table: simulation character
function GameDirector:SendInventory(player)
    self.inventoryRevision = (self.inventoryRevision or 0) + 1
    local inventory = player.inventory
    if not self:SendActorEvent("InventoryReset", self.playerEntity, self.inventoryRevision,
        Inventory.GetTotalWeight(inventory), Inventory.GetWeightLimit(inventory, player)) then
        return
    end
    local equipped = {}
    for _, slot in ipairs(Items.Slots) do
        local item = player.equipment[slot]
        if item then
            equipped[item] = slot
        end
    end
    for index, item in ipairs(inventory.items) do
        self:SendActorEvent("InventoryEntry", self.playerEntity, self.inventoryRevision,
            index, item.definitionId, item.name, item.tier, item.rarity,
            Inventory.GetItemCount(item), item.weight, item.price, equipped[item] or "")
    end
end

--- Validate the inventory snapshot before resolving indices that may have shifted.
-- @param revision number: snapshot version
-- @param action string: requested operation
-- @param index number: one-based inventory position
-- @param slot string: requested equipment slot
-- @param count number: units to drop, zero for the entire stack
-- @param col number: target column
-- @param row number: target row
function GameDirector:OnInventoryRequest(revision, action, index, slot, count, col, row)
    if not self:CanHandleRequests() then
        return
    end
    local state = self.state
    if revision ~= self.inventoryRevision then
        self:SendInventory(state.actors[state.playerId])
        self:SendActorEvent("ActionRejected", self.playerEntity, "Inventory changed")
        return
    end
    if slot == "" then slot = nil end
    if count == 0 then count = nil end
    local result
    if action == "equip" then
        result = TurnSimulator.PlayerEquipItem(state, index, slot)
    elseif action == "unequip" then
        result = TurnSimulator.PlayerUnequipItem(state, slot)
    elseif action == "ammo" then
        result = TurnSimulator.PlayerSelectAmmo(state, index)
    elseif action == "drop" then
        result = TurnSimulator.PlayerDropItem(state, index, count)
    elseif action == "use" then
        result = TurnSimulator.PlayerUseItemOnSelf(state, index)
    elseif action == "throw" then
        result = TurnSimulator.PlayerUseItemOnCell(state, index, col, row)
    else
        result = { ok = false, reason = "Unknown inventory action" }
    end
    self:HandleResult(result)
end

--- Resolves the prefab path declared in NpcTypes[npcType].prefab when it is configured.
-- Normalizes source .prefab paths to product .spawnable paths and resolves them through the asset
-- catalog; failures warn once and return nil so GetPrefabAssetForType can fall back to the legacy
-- SpikyPrefab/MindkickerPrefab properties.
-- @param npcType string: NPC type id from data/NpcTypes.lua
-- @return userdata or nil: resolved SpawnableScriptAssetRef, or nil when no path configured/failed
function GameDirector:ResolveConfiguredNpcPrefab(npcType)
    local definition = NpcTypes[npcType]
    if definition == nil then
        return nil
    end
    local prefabPath = definition.prefab
    if type(prefabPath) ~= "string" or prefabPath == "" then
        return nil
    end

    self.resolvedNpcPrefabs = self.resolvedNpcPrefabs or {}
    local cached = self.resolvedNpcPrefabs[npcType]
    if cached ~= nil then
        return cached
    end

    local asset, productPath, reason = SpawnableAsset.ResolvePrefab(prefabPath)
    if asset == nil then
        self:WarnOnce("NpcPrefab." .. tostring(npcType),
            "GameDirector: cannot resolve prefab '" .. tostring(prefabPath) .. "' for NPC type '"
            .. tostring(npcType) .. "' (catalog path '" .. tostring(productPath) .. "': "
            .. tostring(reason) .. "); using legacy GameDirector prefab property")
        return nil
    end
    self.resolvedNpcPrefabs[npcType] = asset
    return asset
end

--- Returns the SpawnableScriptAssetRef for an NPC type, preferring NpcTypes[npcType].prefab.
-- Falls back to the SpikyPrefab/MindkickerPrefab properties when the configured path is empty or
-- could not be resolved (for example before Asset Processor compiles the prefab to .spawnable).
-- @param npcType string: NPC type id ("spiky" or "mindkicker")
-- @return any: SpawnableScriptAssetRef value or nil when unknown
function GameDirector:GetPrefabAssetForType(npcType)
    local configured = self:ResolveConfiguredNpcPrefab(npcType)
    if configured ~= nil then
        return configured
    end
    if npcType == "spiky" then
        return self.spikyPrefab
    elseif npcType == "mindkicker" then
        return self.mindkickerPrefab
    elseif npcType == "mech_golem" then
        return self.GolemPrefab
    end
    return nil
end

--- Spawns all living NPCs present in the simulation state.
function GameDirector:SpawnNpcs()
    if self.state == nil then
        return
    end
    for _, actorId in ipairs(self.state.actorOrder) do
        local npc = self.state.actors[actorId]
        if npc ~= nil and not npc.isPlayer and npc.alive then
            self:SpawnNpc(npc)
        end
    end
end

--- Requests one NPC prefab spawn and connects OnSpawn before requesting the spawn.
-- @param npc table: simulation NPC character (col/row/isPlayer/npcType)
function GameDirector:SpawnNpc(npc)
    if self.mediator == nil or SpawnableScriptNotificationsBus == nil
        or SpawnableScriptNotificationsBus.Connect == nil then
        self:WarnOnce("SpawnBus", "GameDirector: SpawnableScriptMediator or SpawnableScriptNotificationsBus is unavailable")
        return
    end

    local asset = self:GetPrefabAssetForType(npc.npcType)
    if not SpawnableAsset.IsAssetRefValid(asset) then
        self:WarnOnce("Prefab." .. tostring(npc.npcType),
            "GameDirector: missing or invalid spawnable prefab for NPC type '" .. tostring(npc.npcType) .. "'")
        return
    end

    local ticket = self.mediator:CreateSpawnTicket(asset)
    if ticket == nil then
        self:WarnOnce("Ticket." .. tostring(npc.npcType),
            "GameDirector: CreateSpawnTicket failed for NPC type '" .. tostring(npc.npcType) .. "'")
        return
    end

    local ticketId = ticket:GetId()
    local controller = self
    local handlerTable = {
        --- Receives the spawned entities for this NPC ticket and binds the root entity.
        -- @param handler table: handler table (unused)
        -- @param spawnTicket EntitySpawnTicket: ticket that finished spawning
        -- @param entityList table: spawned entities (prefab ContainerEntity followed by its hierarchy)
        -- @return nil
        OnSpawn = function(handler, spawnTicket, entityList)
            return controller:OnNpcSpawn(ticketId, spawnTicket, entityList)
        end,
    }
    local connection = SpawnableScriptNotificationsBus.Connect(handlerTable, ticketId)
    self.spawnHandlers[ticketId] = {
        handler = connection,
        -- ScriptContext caches callbacks weakly. Keep the Lua listener alive until disconnect.
        listener = handlerTable,
        ticket = ticket,
        actorId = npc.id,
        generation = self.mapGeneration,
    }

    local cell = RectMapGenerator.GetCell(self.state.map, npc.col, npc.row)
    local position = Vector3(0.0, 0.0, 0.0)
    if cell ~= nil then
        position = Vector3(standingPosition(cell))
    end

    local spawned = self.mediator:SpawnAndParentAndTransform(
        ticket, self.entityId, position, Vector3(0.0, 0.0, 0.0), 1.0)
    if not spawned then
        connection:Disconnect()
        self.spawnHandlers[ticketId] = nil
        self:WarnOnce("SpawnFailed." .. tostring(npc.npcType),
            "GameDirector: SpawnAndParentAndTransform failed for '" .. tostring(npc.npcType) .. "'")
    end
end

--- Resolves the entity carrying NpcController inside OnSpawn's entityList.
-- A prefab spawnable contains its ContainerEntity as the root entity (parented to
-- this GameDirector by SpawnAndParentAndTransform); the NPC root child holding
-- NpcController is its direct child and Model is a child of that root child.
-- Uses TransformBus.GetParentId so resolution never depends on list positions.
-- @param entityList table: spawned entity ids delivered by SpawnableScriptNotificationsBus
-- @return EntityId or nil: entity holding NpcController (or best fallback when bus is unavailable)
function GameDirector:ResolveNpcRootEntity(entityList)
    local rootEntity, usedFallback = SpawnableAsset.ResolveRootEntity(entityList)
    if usedFallback then
        -- Fallback when the parent hierarchy cannot be queried: entityList[1] is the ContainerEntity.
        self:WarnOnce("NpcRootFallback",
            "GameDirector: resolving NPC controller entity without TransformBus parent hierarchy")
    end
    return rootEntity
end

--- Handles SpawnableScriptNotificationsBus.OnSpawn for one tracked ticket.
-- Disconnects the per-ticket handler immediately and binds the NPC root child entity.
-- @param expectedTicketId number: ticket id captured when connecting the bus
-- @param spawnTicket EntitySpawnTicket: ticket delivered by the bus
-- @param entityList table: spawned entity ids (includes prefab ContainerEntity first)
function GameDirector:OnNpcSpawn(expectedTicketId, spawnTicket, entityList)
    local entry = self.spawnHandlers[expectedTicketId]
    if entry == nil then
        return
    end
    if spawnTicket ~= nil and spawnTicket:GetId() ~= expectedTicketId then
        return
    end

    if entry.handler ~= nil then
        entry.handler:Disconnect()
        entry.handler = nil
    end
    self.spawnHandlers[expectedTicketId] = nil

    local ticket = entry.ticket
    if not self.active or self.state == nil or entry.generation ~= self.mapGeneration
        or self.mediator == nil then
        if self.mediator ~= nil then
            self.mediator:Despawn(ticket)
        end
        return
    end

    local npc = self.state.actors[entry.actorId]
    if npc == nil or npc.isPlayer or not npc.alive then
        self.mediator:Despawn(ticket)
        return
    end

    local rootEntity = self:ResolveNpcRootEntity(entityList)
    if not isValidEntity(rootEntity) then
        self:WarnOnce("NpcRoot", "GameDirector: NPC spawn produced no valid root entity")
        self.mediator:Despawn(ticket)
        return
    end

    self.npcTickets[npc.id] = ticket
    self.actorIdToEntity[npc.id] = rootEntity
    self.entityToActorId[tostring(rootEntity)] = npc.id

    local cell = RectMapGenerator.GetCell(self.state.map, npc.col, npc.row)
    if cell ~= nil then
        TransformBus.Event.SetWorldTranslation(rootEntity, Vector3(standingPosition(cell)))
        TransformBus.Event.SetWorldRotation(rootEntity, Vector3(0.0, 0.0, 0.0))
    end

    self:SendActorEvent("BindActor", rootEntity, npc.id, false, npc.col, npc.row, self.mapX, self.mapY)
    self:SendActorEvent("ActorRegistered", self.playerEntity, npc.id, rootEntity,
        true, npc.col, npc.row)
end

--- Disconnects pending spawn handlers and despawns every NPC ticket tracked by this director.
-- Used both when changing maps and on deactivation.
function GameDirector:DespawnAllTickets()
    for _, entry in pairs(self.spawnHandlers or {}) do
        if entry.handler ~= nil then
            entry.handler:Disconnect()
            entry.handler = nil
        end
        if self.mediator ~= nil and entry.ticket ~= nil then
            self.mediator:Despawn(entry.ticket)
        end
    end
    self.spawnHandlers = {}

    for _, ticket in pairs(self.npcTickets or {}) do
        if self.mediator ~= nil and ticket ~= nil then
            self.mediator:Despawn(ticket)
        end
    end
    self.npcTickets = {}

    self.actorIdToEntity = {}
    self.entityToActorId = {}
    self:RegisterPlayerMapping()
end

--- Maps a target EntityId to its simulation actorId, or nil when unknown.
-- @param targetEntity EntityId: target entity id
-- @return number or nil: actor id in the simulation state
function GameDirector:ResolveTargetActorId(targetEntity)
    if self.state == nil or not isValidEntity(targetEntity) then
        return nil
    end
    local actorId = self.entityToActorId[tostring(targetEntity)]
    if actorId ~= nil then
        return actorId
    end
    if targetEntity == self.playerEntity then
        return self.state.playerId
    end
    return nil
end

--- Translates the ordered simulation events of a successful action into ActorEvents.
-- NPC events are sent to the NPC entity (and copied to PlayerEntity for UI tracking);
-- player events are sent to PlayerEntity.
-- @param events table: array of event tables produced by TurnSimulator
function GameDirector:HandleSimulationEvents(events)
    for _, ev in ipairs(events or {}) do
        local kind = ev.type
        if kind == "npcSpawned" then
            self:SpawnNpc(self.state.actors[ev.actorId])
        elseif kind == "moved" then
            local char = self.state.actors[ev.actorId]
            local isPlayer = char ~= nil and char.isPlayer == true or (char == nil and ev.isPlayer == true)
            local entity = self.actorIdToEntity[ev.actorId]
            self:SendActorEvent("ActorStepped", entity, ev.actorId, ev.col, ev.row)
            if not isPlayer then
                self:SendActorEvent("ActorStepped", self.playerEntity, ev.actorId, ev.col, ev.row)
            end
        elseif kind == "damaged" then
            local char = self.state.actors[ev.actorId]
            local entity = self.actorIdToEntity[ev.actorId]
            local damageType = tostring(orDefault(ev.damageType, ""))
            self:SendActorEvent("ActorDamaged", entity, ev.actorId,
                orDefault(ev.amount, 0), orDefault(ev.hpLeft, 0), damageType)
            if char ~= nil and not char.isPlayer then
                self:SendActorEvent("ActorDamaged", self.playerEntity, ev.actorId,
                    orDefault(ev.amount, 0), orDefault(ev.hpLeft, 0), damageType)
            end
        elseif kind == "died" then
            local char = self.state.actors[ev.actorId]
            local entity = self.actorIdToEntity[ev.actorId]
            self:SendActorEvent("ActorDied", entity, ev.actorId)
            if char ~= nil and not char.isPlayer then
                self:SendActorEvent("ActorDied", self.playerEntity, ev.actorId)
                self.actorIdToEntity[ev.actorId] = nil
                if entity ~= nil then
                    self.entityToActorId[tostring(entity)] = nil
                end
                local ticket = self.npcTickets[ev.actorId]
                self.npcTickets[ev.actorId] = nil
                if ticket ~= nil and self.mediator ~= nil then
                    self.mediator:Despawn(ticket)
                end
            end
        end
    end
end

--- Sends the outcome of a TurnSimulator.Player* result through ActorEvents.
-- Rejected actions emit ActionRejected; successful actions emit their ordered
-- events, then ActorStats, then TurnStarted (or a final rejection on game over)
-- so PlayerController always clears its awaitingMove flag.
-- @param result table: result from a TurnSimulator.Player* function
function GameDirector:HandleResult(result)
    if self.state == nil then
        return
    end

    if not result.ok then
        self:SendActorEvent("ActionRejected", self.playerEntity, orDefault(result.reason, "Action rejected"))
        return
    end

    self:HandleSimulationEvents(result.events or {})
    self:SendPlayerStats()
    if not self.state.gameOver and self.state.phase == "player" then
        self:SendActorEvent("TurnStarted", self.playerEntity, self.state.playerId,
            self.state.turnNumber, true)
    elseif self.state.gameOver then
        self:SendActorEvent("ActionRejected", self.playerEntity, "Game over")
    end
end

--- PlayerEvents handler: moves the player one hex (consuming a turn on success).
-- @param direction string: movement direction id
function GameDirector:OnMoveRequest(direction)
    if not self:CanHandleRequests() then
        return
    end
    local result = TurnSimulator.PlayerMove(self.state, direction)
    self:HandleResult(result)
end

--- PlayerEvents handler: basic weapon attack on a target entity.
-- @param targetEntity EntityId: target enemy entity
function GameDirector:OnBasicAttackRequest(targetEntity)
    if not self:CanHandleRequests() then
        return
    end
    local targetId = self:ResolveTargetActorId(targetEntity)
    local result = TurnSimulator.PlayerBasicAttack(self.state, targetId)
    self:HandleResult(result)
end

--- PlayerEvents handler: uses an ability aimed at an actor entity.
-- @param abilityId string: ability id in data/Abilities.lua
-- @param targetEntity EntityId: target actor entity
function GameDirector:OnAbilityOnActorRequest(abilityId, targetEntity)
    if not self:CanHandleRequests() then
        return
    end
    local targetId = self:ResolveTargetActorId(targetEntity)
    local result = TurnSimulator.PlayerUseAbilityOnActor(self.state, abilityId, targetId)
    self:HandleResult(result)
end

--- PlayerEvents handler: uses an ability aimed at a grid cell.
-- @param abilityId string: ability id in data/Abilities.lua
-- @param col number: target column
-- @param row number: target row
function GameDirector:OnAbilityOnCellRequest(abilityId, col, row)
    if not self:CanHandleRequests() then
        return
    end
    local result = TurnSimulator.PlayerUseAbilityOnCell(self.state, abilityId, col, row)
    self:HandleResult(result)
end

--- PlayerEvents handler: spends one attribute point (free action).
-- @param attributeKey string: lowercase attribute key ("strength", "dexterity", "intelligence", "constitution")
function GameDirector:OnSpendAttributeRequest(attributeKey)
    if not self:CanHandleRequests() then
        return
    end
    local result = TurnSimulator.PlayerSpendAttribute(self.state, attributeKey)
    self:HandleResult(result)
end

--- PlayerEvents handler: spends ability points to unlock or improve an ability (free action).
-- @param abilityId string: ability id belonging to the player's class
function GameDirector:OnSpendAbilityRequest(abilityId)
    if not self:CanHandleRequests() then
        return
    end
    local result = TurnSimulator.PlayerSpendAbility(self.state, abilityId)
    self:HandleResult(result)
end

--- PlayerEvents handler: ends the player's turn and runs the NPC phase.
function GameDirector:OnEndTurnRequest()
    if not self:CanHandleRequests() then
        return
    end
    local result = TurnSimulator.PlayerEndTurn(self.state)
    self:HandleResult(result)
end

--- Rebuilds the simulation and NPC spawns on a new map after MapEvents.LoadMap succeeded.
-- Despawns previous NPC tickets, generates the new map, positions the player on
-- the given arrival cell, spawns new NPCs and re-sends player bindings.
-- @param mapX number: new world map column
-- @param mapY number: new world map row
-- @param col number: player arrival column
-- @param row number: player arrival row
function GameDirector:MapEntered(mapX, mapY, col, row)
    if not self.active or self.mediator == nil then
        return
    end

    local prevPlayer = nil
    local itemRng = self.state and self.state.itemRng
    if self.state ~= nil then
        prevPlayer = self.state.actors[self.state.playerId]
    end

    self:DespawnAllTickets()
    self:CreateSimulationState(mapX, mapY, col, row)
    -- Travel starts a new encounter but must not restart the loot sequence.
    self.state.itemRng = itemRng or self.state.itemRng

    local player = self.state.actors[self.state.playerId]
    local targetCell = nil
    if type(col) == "number" and type(row) == "number" then
        targetCell = RectMapGenerator.GetCell(self.state.map, col, row)
    end
    if targetCell == nil then
        targetCell = HexMovement.FindStartCell(self.state.map, 0, 0)
    end
    if player ~= nil and targetCell ~= nil then
        carryOverPlayerProgression(prevPlayer, player)
        player.col = targetCell.col
        player.row = targetCell.row
        TransformBus.Event.SetWorldTranslation(self.playerEntity, Vector3(standingPosition(targetCell)))
    end

    self:SpawnNpcs()
    self:SyncPlayerView()
end

return GameDirector
