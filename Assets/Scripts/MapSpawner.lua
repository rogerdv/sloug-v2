-- Generates the rectangular map and spawns its prefabs as children of this entity.
-- Every cell keeps its spawn tickets so the map can be cleaned up.
local MapConfig = require("Assets.Scripts.Globals.MapConfig")
local Decorations = require("Assets.Scripts.data.Decorations")
local RectMapGenerator = require("Assets.Scripts.sim.RectMapGenerator")
local GridCoordinates = require("Assets.Scripts.Utils.GridCoordinates")

local MapSpawner = {
    Properties = {
        MapEventsAsset = { default = ScriptEventsAssetRef(), description = "MapEvents.scriptevents, used to receive LoadMap" },
        TileGround = { default = SpawnableScriptAssetRef(), description = "Normal tile prefab" },
        TileWater = { default = SpawnableScriptAssetRef(), description = "Water tile prefab" },
        Tree = { default = SpawnableScriptAssetRef(), description = "Tree prefab" },
        Rock = { default = SpawnableScriptAssetRef(), description = "Rock prefab" },
        Grass = { default = SpawnableScriptAssetRef(), description = "Grass prefab" },
        Exit = { default = SpawnableScriptAssetRef(), description = "Border access point prefab" },
        ExitDown = { default = SpawnableScriptAssetRef(), description = "Way down prefab (inside the map)" },
        ExitUp = { default = SpawnableScriptAssetRef(), description = "Way up prefab (inside the map)" },
    }
}

-- Cell terrain or decoration id -> property holding its prefab.
local PREFAB_PROPERTIES = {
    ground = "TileGround",
    water = "TileWater",
    tree = "Tree",
    rock = "Rock",
    grass = "Grass",
    exit = "Exit",
    down = "ExitDown",
    up = "ExitUp",
}

-- Side name -> yaw of the exit prefab, in degrees (north = +Y, east = +X).
local EXIT_YAW = { north = 90.0, east = 0.0, south = 270.0, west = 180.0 }

--- Generates the map and requests all its spawns.
function MapSpawner:OnActivate()
    self.mediator = SpawnableScriptMediator()
    self.failedPrefabs = {} -- prefab keys already reported
    self.map = RectMapGenerator.Generate(MapConfig, Decorations)
    self:SpawnMap()

    if MapEvents ~= nil then
        self.mapEventsHandler = MapEvents.Connect(self)
    else
        Debug.Warning(false, "MapSpawner: MapEvents is not registered; set MapEventsAsset to change maps")
    end
end

--- Replaces the current map with another one of the world (MapEvents).
-- @param mapX number: map column in the world
-- @param mapY number: packed map row (includes the depth)
-- @return boolean: true, so the caller knows a spawner handled the request
function MapSpawner:LoadMap(mapX, mapY)
    self:CleanupMap()
    self.map = RectMapGenerator.Generate(MapConfig, Decorations, mapX, mapY)
    self:SpawnMap()
    return true
end

--- Despawns everything this component created.
function MapSpawner:OnDeactivate()
    if self.mapEventsHandler ~= nil then
        self.mapEventsHandler:Disconnect()
        self.mapEventsHandler = nil
    end
    self:CleanupMap()
    self.mediator = nil
end

--- Spawns one prefab on a cell and stores its ticket in the cell.
-- @param cell table: target cell
-- @param slot string: ticket name inside cell.spawnTickets ("tile", "decoration", "exit")
-- @param prefabKey string: key of PREFAB_PROPERTIES
-- @param position Vector3: position relative to this entity
-- @param yaw number: rotation around Z, in degrees
function MapSpawner:SpawnOnCell(cell, slot, prefabKey, position, yaw)
    local propertyName = PREFAB_PROPERTIES[prefabKey]
    local asset = propertyName and self.Properties[propertyName]
    local ticket = asset and self.mediator:CreateSpawnTicket(asset)

    local spawned = ticket and self.mediator:SpawnAndParentAndTransform(
        ticket, self.entityId, position, Vector3(0.0, 0.0, yaw), 1.0)

    if spawned then
        cell.spawnTickets[slot] = ticket
    elseif not self.failedPrefabs[prefabKey] then
        -- Report each missing prefab once instead of once per tile.
        self.failedPrefabs[prefabKey] = true
        Debug.Warning(false, "MapSpawner: could not spawn '" .. prefabKey .. "'; check its prefab property")
    end
end

--- Spawns the tile, decoration and access point of every cell.
function MapSpawner:SpawnMap()
    for _, cell in ipairs(self.map.cellOrder) do
        cell.spawnTickets = {}
        local x, y, z = GridCoordinates.ToWorld(cell.col, cell.row, cell.elevation,
            MapConfig.TILE_SIZE, MapConfig.HEIGHT_STEP)
        local position = Vector3(x, y, z)
        self:SpawnOnCell(cell, "tile", cell.terrain, position, MapConfig.TILE_YAW)

        -- Decorations and exits stand on the tile's top face.
        local top = position + Vector3(0.0, 0.0, MapConfig.TILE_TOP)
        if cell.decoration then
            -- Yaw derived from the coordinates: varied but the same on every load.
            local yaw = (cell.col * 73 + cell.row * 151) % 360
            self:SpawnOnCell(cell, "decoration", cell.decoration, top, yaw)
        end
        if cell.exit then
            -- Face the side of the map the exit leads to.
            local sideName = RectMapGenerator.SIDE_NAMES[cell.exit.side]
            local prefabKey = (sideName == "down" or sideName == "up") and sideName or "exit"
            self:SpawnOnCell(cell, "exit", prefabKey, top, EXIT_YAW[sideName] or 0.0)
        end
    end
end

--- Despawns every stored ticket and discards the map.
function MapSpawner:CleanupMap()
    if not self.map then
        return
    end
    for _, cell in ipairs(self.map.cellOrder) do
        -- Order is irrelevant here: every ticket is released.
        for _, ticket in pairs(cell.spawnTickets or {}) do
            self.mediator:Despawn(ticket)
        end
        cell.spawnTickets = nil
    end
    self.map = nil
end

return MapSpawner
