-- Exercise the weak EBus cache with two NPCs and the player visual.
-- Run from the project root using Lua 5.4.
local listeners = setmetatable({}, { __mode = "v" })
local tickets, disconnected = {}, {}

--- Return a dummy engine value.
local function stub() return {} end

--- Simulate a successful engine operation.
local function success() return true end

--- Return a fake ticket identifier.
-- @param ticket table: simulated spawn ticket
local function getId(ticket) return ticket.id end

--- Create a distinct pending ticket.
local function createTicket()
    local ticket = { id = #tickets + 1, GetId = getId }
    tickets[ticket.id] = ticket
    return ticket
end

--- Record disconnection without holding a listener reference.
-- @param connection table: simulated EBus connection
local function disconnect(connection)
    disconnected[connection.id] = true
end

--- Mirror ScriptContext's weak reference to the handler table.
-- @param listener table: Lua callbacks
-- @param id number: spawn ticket id
local function connect(listener, id)
    listeners[id] = listener
    return { id = id, Disconnect = disconnect }
end

--- Provide a mediator that delays completion until after garbage collection.
local function mediator()
    return { CreateSpawnTicket = createTicket, SpawnAndParentAndTransform = success, Despawn = stub }
end

--- Replace only the engine asset lookup in the isolated component environment.
-- @param name string: module path
local function loadModule(name)
    if name == "Assets.Scripts.Globals.SpawnableAsset" then
        return { IsAssetRefValid = success, ResolvePrefab = stub }
    end
    return require(name)
end

local env = setmetatable({
    require = loadModule, EntityId = stub, ScriptEventsAssetRef = stub,
    SpawnableScriptAssetRef = stub, Vector3 = stub, SpawnableScriptMediator = mediator,
    SpawnableScriptNotificationsBus = { Connect = connect },
}, { __index = _ENV })
local director = assert(loadfile("Assets/Scripts/GameDirector.lua", "t", env))()
local player = assert(loadfile("Assets/Scripts/PlayerController.lua", "t", env))()
director.spawnHandlers = {}
director.GetPrefabAssetForType = stub
director.mediator = mediator()
director.state = require("Assets.Scripts.sim.TurnSimulator").CreateState({ waves = true })
director:SpawnNpcs()
player.classId = "mage"
player:StartClassVisualSpawn()
assert(#tickets == 3)
collectgarbage("collect")
for id = 1, #tickets do
    print("Ticket", id, type(listeners[id] and listeners[id].OnSpawn))
end
for id, ticket in ipairs(tickets) do
    local listener = assert(listeners[id], "OnSpawn listener collected before delivery")
    -- Inactive components must release the connection without binding an actor.
    listener:OnSpawn(ticket, {})
    assert(disconnected[id])
end
collectgarbage("collect")
assert(next(listeners) == nil, "Listener retained after disconnection")
print("Spawn callback lifetime tests passed")

local Spawn = require("Assets.Scripts.Globals.SpawnableAsset")
-- Simulate the checked indexing of the reflected AZStd::vector.
-- @param values table: dense array of fake EntityIds
local function vector(values)
    return setmetatable({}, {
        -- Return the exact number of elements exposed by the vector.
        __len = function() return #values end,
        -- @param self table: vector proxy
        -- @param index number: one-based Lua index
        __index = function(self, index)
            assert(index >= 1 and index <= #values, "EntityId vector index out of bounds: " .. index)
            return values[index]
        end,
    })
end

-- Return a valid fake EntityId.
local function entity()
    return { IsValid = function() return true end }
end

local container, root, model = entity(), entity(), entity()
assert(Spawn.ResolveRootEntity(vector({})) == nil)
assert(Spawn.ResolveRootEntity(vector({ container })) == container)
assert(Spawn.ResolveRootEntity(vector({ container, root, model })) == root)
assert(Spawn.ResolveRootEntity({ container, root, model }) == root)
print("Spawn vector bounds tests passed")
