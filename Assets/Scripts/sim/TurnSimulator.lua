-- Turn-based battle simulator coordinating player actions, NPC turns, XP rewards and round transitions.
-- Pure module: mutates the supplied state table in place, performs no O3DE calls, never touches globals,
-- never uses math.random and never lets pairs() iteration order affect results.
--
-- Round model (Game design and loop.txt / Player and NPCs.txt):
--   * The player chooses ONE turn-consuming action (move 1 hex, basic attack, cast/activate ability, or End Turn)
--     during state.phase == "player". Spending attribute points or ability points and toggling a sustained
--     ability OFF are FREE actions (consumedTurn == false): they do not advance the turn or trigger NPCs.
--   * On an invalid action (result.ok == false) nothing mutates, no turn is consumed and result.events == {}.
--   * After a turn-consuming player action (when result.consumedTurn == true and the game is not over):
--       1. state.phase becomes "npc" and a "turnPhase" event (isPlayerTurn = false) is emitted.
--       2. Every living NPC in state.actorOrder order runs its start-of-turn step (turnLock snapshot BEFORE
--          statuses tick, then sustain upkeep + status tick + regen + aura pulses, then "turnStarted").
--          If it is alive and CanActNow it executes its single NPC action (RunNpcTurn); if paralyzed it loses
--          that action. If the player dies during the NPC phase, NPC processing stops immediately.
--       3. If the player is still alive: state.turnNumber += 1, state.phase = "player", and the player runs
--          its start-of-turn step (upkeep/statuses/regen/auras, then "turnStarted" with isPlayerTurn = true).
--   * At most ONE NPC pass runs per player turn-consuming action (NPCs never chain extra rounds on their own).
--   * Player death at any point sets state.gameOver = true, state.phase = "gameover" and emits one "gameOver"
--     event (never duplicated).
--
-- State table created by CreateState(opts):
--   map          : generated map (defaults to RectMapGenerator.Generate(MapConfig, Decorations), identical to
--                  MapSpawner and PlayerController, or opts.map when injected for tests)
--   rng          : Rng stream dedicated to combat/placement rolls (seed = opts.seed or MapConfig.MAP_SEED)
--   actors       : map { [actorId] = char } (player id is state.playerId = 1; NPC ids start at 2)
--   actorOrder   : ordered array of actor ids (player first, then NPCs in creation order)
--   playerId     : actor id of the player
--   turnNumber   : integer round number (starts at 1, incremented at the start of each new player phase)
--   phase        : "player" | "npc" | "gameover"
--   gameOver     : boolean
--
-- Every Player* function returns a result table:
--   { ok = boolean, reason = string|nil, consumedTurn = boolean, events = table }
--   where events is the ordered array of all events from the player action AND (if consumedTurn) the NPC
--   phase and next-round start. Event tables use primitive fields plus actorId of the affected actor.

local MapConfig = require("Assets.Scripts.Globals.MapConfig")
local Decorations = require("Assets.Scripts.data.Decorations")
local Abilities = require("Assets.Scripts.data.Abilities")
local AbilitySystem = require("Assets.Scripts.sim.AbilitySystem")
local CharacterStats = require("Assets.Scripts.sim.CharacterStats")
local CombatSystem = require("Assets.Scripts.sim.CombatSystem")
local HexMovement = require("Assets.Scripts.sim.HexMovement")
local Inventory = require("Assets.Scripts.sim.Inventory")
local ItemSystem = require("Assets.Scripts.sim.ItemSystem")
local RectMapGenerator = require("Assets.Scripts.sim.RectMapGenerator")
local Rng = require("Assets.Scripts.sim.Rng")
local GridCoordinates = require("Assets.Scripts.Utils.GridCoordinates")

local TurnSimulator = {}

TurnSimulator.DEFAULT_MIN_SPAWN_DISTANCE = 5 -- Default minimum hex distance from player for initial NPC spawns
TurnSimulator.NEXT_ID_START = 2               -- First NPC actor id (player is always id 1)
TurnSimulator.DEFAULT_LOOT_CHANCE = 0.35      -- Chance that a slain NPC drops one generated item
TurnSimulator.LOOT_STREAM_SALT = 7919         -- Salt hashed into the seed of the separate item RNG stream

--- Builds the default spawn roster ({ npcType, count }) when opts.roster is not given.
-- Constructed inside a function so no mutable table lives at module scope.
-- @return table: array of { npcType = string, count = number }
local function defaultRoster()
    return {
        { npcType = "spiky", count = 4 },
        { npcType = "mindkicker", count = 2 },
    }
end

--- Flattens a roster array of { npcType, count } into an ordered list of npcType strings.
-- @param roster table: array of { npcType = ..., count = ... }
-- @return table: ordered array of npcType strings (length = sum of counts)
local function flattenRoster(roster)
    local result = {}
    for _, entry in ipairs(roster or {}) do
        local count = entry.count or 0
        for _ = 1, count do
            result[#result + 1] = entry.npcType
        end
    end
    return result
end

--- Checks game-over condition once: when the player is dead, sets gameOver/phase and emits "gameOver" once.
-- @param state table: simulation state
-- @param events table: event array to append to when transitioning to game over
-- @return boolean: true if state.gameOver is now true
local function checkGameOver(state, events)
    if state.gameOver then
        return true
    end
    local player = state.actors[state.playerId]
    if not player or not player.alive then
        state.gameOver = true
        state.phase = "gameover"
        events[#events + 1] = {
            type = "gameOver",
            actorId = state.playerId,
            turnNumber = state.turnNumber,
        }
        return true
    end
    return false
end

--- Appends every event from src into dst (preserving order).
-- @param dst table: destination array
-- @param src table: source array
local function appendEvents(dst, src)
    for _, event in ipairs(src or {}) do
        dst[#dst + 1] = event
    end
end

--- Runs the start-of-turn sequence for one character and appends its events to events.
-- Order:
--   1. Snapshot turnLock { canAct, canMove, canAttack } from statuses BEFORE durations tick down.
--   2. CharacterStats.AdvanceTurnStart (sustain upkeep, status DoT/expiry, HP/energy regen). Any "died"
--      events produced by status damage are credited through CombatSystem.RewardPlayerForKill (covers
--      bleeding ticks killing an NPC engaged by the player even when killerId is nil or the player).
--   3. If still alive: char.turnLock = snapshot; otherwise turnLock = nil. Then aura pulses.
--   4. If still alive and game is not over: emit "turnStarted" for char.
-- @param state table: simulation state
-- @param char table: character whose turn starts
-- @param events table: event array to append into
local function startTurnFor(state, char, events)
    if not char or not char.alive then
        return
    end

    local lock = {
        canAct = AbilitySystem.CanAct(char.statuses),
        canMove = AbilitySystem.CanMove(char.statuses),
        canAttack = AbilitySystem.CanAttack(char.statuses),
    }

    local turnEvents = CharacterStats.AdvanceTurnStart(char)
    appendEvents(events, turnEvents)

    -- Credit XP for any kills caused by status damage at turn start (RewardPlayerForKill is idempotent).
    for _, ev in ipairs(turnEvents) do
        if ev.type == "died" then
            local victim = state.actors[ev.actorId]
            if victim and not victim.isPlayer then
                CombatSystem.RewardPlayerForKill(state, victim, ev.killerId, events)
            end
        end
    end

    if char.alive then
        char.turnLock = lock
        local auraEvents = CombatSystem.PulseSustainedAuras(state, char)
        appendEvents(events, auraEvents)
    else
        char.turnLock = nil
    end

    if checkGameOver(state, events) then
        return
    end

    if char.alive then
        events[#events + 1] = {
            type = "turnStarted",
            actorId = char.id,
            turnNumber = state.turnNumber,
            isPlayerTurn = char.isPlayer,
        }
    end
end

--- Advances from the player's turn-consuming action through the NPC phase into the next player round.
-- Does nothing if state.gameOver is already set. Emits "turnPhase" (isPlayerTurn = false) on entering NPC phase.
-- @param state table: simulation state (mutated in place)
-- @param events table: event array receiving turnPhase, NPC and next-turn start events
local function advanceNpcPhaseAndNextRound(state, events)
    if state.gameOver or checkGameOver(state, events) then
        return
    end

    state.phase = "npc"
    events[#events + 1] = {
        type = "turnPhase",
        actorId = state.playerId,
        isPlayerTurn = false,
        turnNumber = state.turnNumber,
    }

    -- One pass over NPCs in actorOrder (never pairs order). Player is not touched here (isPlayer true).
    for _, id in ipairs(state.actorOrder) do
        local npc = state.actors[id]
        if npc and not npc.isPlayer and npc.alive then
            startTurnFor(state, npc, events)
            if npc.alive and CombatSystem.CanActNow(npc) then
                local npcEvents = CombatSystem.RunNpcTurn(state, npc)
                appendEvents(events, npcEvents)
            end
            -- Stop NPC processing immediately if the player died during this NPC's action.
            if checkGameOver(state, events) then
                return
            end
        end
    end

    if not state.gameOver then
        local player = state.actors[state.playerId]
        state.turnNumber = state.turnNumber + 1
        state.phase = "player"
        startTurnFor(state, player, events)
        TurnSimulator.UpdateWaves(state, events)
    end
end

--- Places NPCs deterministically on walkable, unoccupied map cells.
-- Uses a single random starting offset in the map's walkable list,
-- then scans cyclically in cellOrder order with three relaxation passes: >= minSpawnDistance from player,
-- then >= 2, then any unoccupied walkable cell. NPC positions are written to char.col and char.row, which
-- are the single source of truth for GameDirector's visual spawning.
-- @param state table: simulation state (player already placed)
-- @param npcs table: ordered array of NPC character tables to place
-- @param minSpawnDistance number: desired minimum hex distance to the player
local function placeNpcs(state, npcs, minSpawnDistance)
    local walkable = {}
    for _, cell in ipairs(state.map.cellOrder or {}) do
        if cell.walkable == true and not (state.waves and cell.exit) then
            walkable[#walkable + 1] = cell
        end
    end
    if #walkable == 0 then
        return
    end

    local occupied = {}
    local player = state.actors[state.playerId]
    occupied[RectMapGenerator.Key(player.col, player.row)] = true
    for _, id in ipairs(state.actorOrder) do
        local npc = state.actors[id]
        if npc.alive and not npc._needsPlacement and npc.col ~= nil and npc.row ~= nil
            and (npc.col ~= player.col or npc.row ~= player.row) then
            occupied[RectMapGenerator.Key(npc.col, npc.row)] = true
        end
    end

    local rng = state.waves and state.waves.rng or state.rng
    local cursor = rng:Int(1, #walkable)

    --- Finds the next free walkable cell at distance >= minDist from the player, or nil.
    -- @param minDist number: minimum hex distance to the player
    -- @return table or nil: chosen cell
    local function findFreeCell(minDist)
        for _ = 1, #walkable do
            local cell = walkable[cursor]
            cursor = (cursor % #walkable) + 1 -- advance circular cursor
            local key = RectMapGenerator.Key(cell.col, cell.row)
            if not occupied[key] and GridCoordinates.Distance(cell.col, cell.row, player.col, player.row) >= minDist then
                occupied[key] = true
                return cell
            end
        end
        return nil
    end

    -- Collect NPCs that still need a position (only those without pre-assigned coords, if any).
    local unplaced = {}
    for _, npc in ipairs(npcs) do
        if npc._needsPlacement then
            unplaced[#unplaced + 1] = npc
            npc._needsPlacement = nil
        end
    end

    local passes = { minSpawnDistance, 2, 1 }
    for _, minDist in ipairs(passes) do
        local remaining = {}
        for _, npc in ipairs(unplaced) do
            local cell = findFreeCell(minDist)
            if cell then
                npc.col = cell.col
                npc.row = cell.row
            else
                remaining[#remaining + 1] = npc
            end
        end
        unplaced = remaining
        if #unplaced == 0 then
            break
        end
    end

    -- Waves only register actors that fit. Preserve the legacy fixed roster fallback.
    if state.waves then
        return #npcs - #unplaced
    end
    for _, npc in ipairs(unplaced) do
        npc.col = player.col
        npc.row = player.row
    end
end

--- Spawn reinforcements at player phase boundaries, then one boss after all kills.
-- @param state table: simulation for the current map visit
-- @param events table or nil: ordered events; initial actors are bound by SpawnNpcs
function TurnSimulator.UpdateWaves(state, events)
    local waves = state.waves
    if not waves or state.gameOver or waves.bossId then
        return
    end
    local boss = waves.number == waves.total
    if boss then
        for _, id in ipairs(state.actorOrder) do
            if id ~= state.playerId and state.actors[id].alive then
                return
            end
        end
    elseif state.turnNumber < waves.nextTurn then
        return
    end

    local batch = {}
    for i = 1, (boss and 1 or waves.size) do
        local npc = CharacterStats.CreateNpc({
            id = #state.actorOrder + i,
            npcType = waves.pool[waves.rng:Int(1, #waves.pool)],
        })
        if npc then
            npc._needsPlacement = true
            if boss then
                npc.isBoss = true
                npc.name = npc.name .. " (Boss)"
                npc.baseAttributes.constitution = npc.baseAttributes.constitution * 3
                npc.baseAttributes.strength = npc.baseAttributes.strength * 2
                npc.xpReward = npc.xpReward * 3
                CharacterStats.Recalculate(npc)
                npc.hp = npc.derived.maxHp
            end
            batch[#batch + 1] = npc
        end
    end
    local placed = placeNpcs(state, batch, waves.distance) or 0
    if placed == 0 then
        return -- Retry next turn when a tile may be free.
    end
    for i = 1, placed do
        local npc = batch[i]
        state.actors[npc.id] = npc
        state.actorOrder[#state.actorOrder + 1] = npc.id
        if events then
            events[#events + 1] = { type = "npcSpawned", actorId = npc.id }
        end
    end
    if boss then
        waves.bossId = batch[1].id
    else
        waves.number = waves.number + 1
        waves.nextTurn = state.turnNumber + 5
    end
end

--- Creates a complete deterministic simulation state (player with a class + NPCs with types, no classes).
-- opts fields (all optional):
--   playerClass     : class id from data/Classes.lua (default "mage")
--   seed            : integer seed for placement/combat Rng stream (default MapConfig.MAP_SEED)
--   map             : prebuilt map table (default RectMapGenerator.Generate(MapConfig, Decorations))
--   mapConfig       : map generator config when map is not supplied (default MapConfig)
--   decorations     : decorations table when map is not supplied (default Decorations)
--   roster          : array of { npcType = ..., count = ... } (default: 4 spiky + 2 mindkicker)
--   waves           : use roster counts as selection weights for recurring waves
--   npcSpawns       : explicit array of { npcType = ..., col = ..., row = ... } (overrides roster placement)
--   minSpawnDistance: minimum initial NPC distance to player (default 5)
--   playerStart     : { col, row } where the player appears, e.g. the arrival tile after
--                     travelling; NPCs are placed away from it (default: near the map center)
-- @param opts table or nil: options table
-- @return table: new simulation state
function TurnSimulator.CreateState(opts)
    local options = opts or {}
    local map = options.map or RectMapGenerator.Generate(options.mapConfig or MapConfig, options.decorations or Decorations)
    local mapConfig = options.mapConfig or MapConfig
    local seed = options.seed or mapConfig.MAP_SEED

    local state = {
        map = map,
        rng = Rng.New(seed),
        -- Dedicated deterministic stream for item generation/loot so combat and placement
        -- random sequences stay unchanged by the item system.
        itemRng = Rng.New(Rng.Hash(seed or 0, TurnSimulator.LOOT_STREAM_SALT)),
        lootEnabled = options.lootEnabled ~= false,
        lootChance = type(options.lootChance) == "number" and options.lootChance or TurnSimulator.DEFAULT_LOOT_CHANCE,
        actors = {},
        actorOrder = {},
        playerId = 1,
        turnNumber = 1,
        phase = "player",
        gameOver = false,
    }

    local requested = options.playerStart
    local startCell = (requested and RectMapGenerator.GetCell(map, requested.col, requested.row))
        or HexMovement.FindStartCell(map, 0, 0)
        or { col = 0, row = 0, elevation = 0, walkable = true }
    local player = CharacterStats.CreatePlayer({
        id = 1,
        classId = options.playerClass or "mage",
        col = startCell.col,
        row = startCell.row,
    })
    state.actors[player.id] = player
    state.actorOrder[#state.actorOrder + 1] = player.id

    if options.waves and options.npcSpawns == nil then
        local pool = flattenRoster(options.roster or defaultRoster())
        if #pool > 0 then
            local size = math.max(map.width or mapConfig.MAP_WIDTH, map.height or mapConfig.MAP_HEIGHT)
            local rng = Rng.New(Rng.Hash(seed, map.seed or 0, 517))
            state.waves = {
                rng = rng, pool = pool, number = 0, nextTurn = 1,
                total = size > 50 and rng:Int(12, 15) or rng:Int(8, 10),
                size = math.max(1, math.floor(size / 20)),
                distance = options.minSpawnDistance or TurnSimulator.DEFAULT_MIN_SPAWN_DISTANCE,
            }
            TurnSimulator.UpdateWaves(state)
        end
        return state
    end

    local npcList = {}
    local nextId = TurnSimulator.NEXT_ID_START

    if options.npcSpawns ~= nil then
        for _, spawnSpec in ipairs(options.npcSpawns) do
            local npc = CharacterStats.CreateNpc({
                id = nextId,
                npcType = spawnSpec.npcType,
                col = spawnSpec.col,
                row = spawnSpec.row,
            })
            if npc then
                npc._needsPlacement = false
                state.actors[npc.id] = npc
                state.actorOrder[#state.actorOrder + 1] = npc.id
                npcList[#npcList + 1] = npc
                nextId = nextId + 1
            end
        end
    else
        local npcTypes = flattenRoster(options.roster or defaultRoster())
        for _, npcType in ipairs(npcTypes) do
            local npc = CharacterStats.CreateNpc({
                id = nextId,
                npcType = npcType,
                col = nil,
                row = nil,
            })
            if npc then
                npc._needsPlacement = true
                state.actors[npc.id] = npc
                state.actorOrder[#state.actorOrder + 1] = npc.id
                npcList[#npcList + 1] = npc
                nextId = nextId + 1
            end
        end
    end

    -- Only run random placement pass when at least one NPC still needs placement (npcSpawns case avoids RNG).
    local needsRandomPlacement = false
    for _, npc in ipairs(npcList) do
        if npc._needsPlacement then
            needsRandomPlacement = true
            break
        end
    end
    if needsRandomPlacement then
        placeNpcs(state, npcList, options.minSpawnDistance or TurnSimulator.DEFAULT_MIN_SPAWN_DISTANCE)
    end

    return state
end

--- Returns the living actor standing at (col, row), or nil.
-- @param state table: simulation state
-- @param col number: column
-- @param row number: row
-- @return table or nil: living character on that cell
function TurnSimulator.GetActorAt(state, col, row)
    return CombatSystem.GetLivingActorAt(state, col, row)
end

--- Validates that a player command can be executed right now.
-- @param state table: simulation state
-- @return boolean, string or nil, table or nil: allowed, rejection reason, player character table
local function canPlayerAct(state)
    if state.gameOver then
        return false, "Game is over", nil
    end
    if state.phase ~= "player" then
        return false, "Not the player's phase", nil
    end
    local player = state.actors[state.playerId]
    if not player or not player.alive then
        return false, "Player is dead", nil
    end
    return true, nil, player
end

--- Builds the uniform result table returned by every Player* function.
-- @param ok boolean: whether the command succeeded
-- @param reason string or nil: rejection reason when ok is false
-- @param consumedTurn boolean: whether a full round transition was triggered
-- @param events table or nil: event array (defaults to a new empty array)
-- @return table: { ok, reason, consumedTurn, events }
local function makeResult(ok, reason, consumedTurn, events)
    return {
        ok = ok and true or false,
        reason = reason,
        consumedTurn = consumedTurn and true or false,
        events = events or {},
    }
end

--- Rolls generated loot for every NPC death event not processed yet and stores what fits in the
-- player inventory. Uses state.itemRng (separate from state.rng) so item generation is deterministic
-- and never disturbs combat/placement randomness.
-- @param state table: simulation state
-- @param events table: event array to append lootCollected / lootLost events into
local function processLoot(state, events)
    if state.lootEnabled == false or type(state.itemRng) ~= "table" then
        return
    end
    local player = state.actors[state.playerId]
    if not player or not player.alive then
        return
    end
    local level = (player.sheet and player.sheet.level) or 1
    local pending = {}
    for _, ev in ipairs(events) do
        if ev.type == "died" and not ev.lootProcessed then
            local victim = state.actors[ev.actorId]
            if victim and not victim.isPlayer then
                ev.lootProcessed = true
                local item = ItemSystem.RollLoot(state.itemRng, {
                    playerLevel = level,
                    dropChance = state.lootChance or TurnSimulator.DEFAULT_LOOT_CHANCE,
                })
                if item ~= nil then
                    local ok, reason = Inventory.AddItem(player.inventory, item, player)
                    if ok then
                        pending[#pending + 1] = {
                            type = "lootCollected",
                            actorId = player.id,
                            victimId = victim.id,
                            itemId = item.definitionId or item.id,
                            name = item.name,
                            tier = item.tier,
                            rarity = item.rarity,
                            count = Inventory.GetItemCount(item),
                        }
                    else
                        pending[#pending + 1] = {
                            type = "lootLost",
                            actorId = player.id,
                            victimId = victim.id,
                            itemId = item.definitionId or item.id,
                            tier = item.tier,
                            rarity = item.rarity,
                            reason = reason or "Inventory full",
                        }
                    end
                end
            end
        end
    end
    for _, ev in ipairs(pending) do
        events[#events + 1] = ev
    end
end

--- Spends one attribute point on the player (free action: consumesTurn == false, NPCs do not act).
-- @param state table: simulation state
-- @param attributeKey string: "strength", "dexterity", "intelligence" or "constitution"
-- @return table: result table
function TurnSimulator.PlayerSpendAttribute(state, attributeKey)
    local allowed, reason, player = canPlayerAct(state)
    if not allowed then
        return makeResult(false, reason, false, {})
    end

    local ok, err = CharacterStats.SpendAttributePoint(player, attributeKey)
    if not ok then
        return makeResult(false, err, false, {})
    end

    local events = {
        {
            type = "attributeSpent",
            actorId = player.id,
            attributeKey = attributeKey,
            attributeValue = player.baseAttributes[attributeKey],
            attributePointsLeft = player.sheet.attributePoints,
        },
    }
    return makeResult(true, nil, false, events)
end

--- Spends ability points to unlock or improve one of the player's abilities (free action, consumesTurn == false).
-- @param state table: simulation state
-- @param abilityId string: ability id belonging to the player's class ability set
-- @return table: result table
function TurnSimulator.PlayerSpendAbility(state, abilityId)
    local allowed, reason, player = canPlayerAct(state)
    if not allowed then
        return makeResult(false, reason, false, {})
    end

    local ok, err = CharacterStats.SpendAbilityPoint(player, abilityId)
    if not ok then
        return makeResult(false, err, false, {})
    end

    local events = {
        {
            type = "abilityImproved",
            actorId = player.id,
            abilityId = abilityId,
            abilityLevel = player.sheet.levels[abilityId],
            abilityPointsLeft = player.sheet.abilityPoints,
        },
    }
    return makeResult(true, nil, false, events)
end

--- Moves the player one hex in direction and (if valid) advances through the NPC phase to the next round.
-- Validates CanMoveNow (turnLock / paralyzed), HexMovement.ValidateStep (walkable, elevation, distance 1)
-- and that no living actor occupies the destination. On failure nothing mutates.
-- @param state table: simulation state
-- @param direction string: "North", "South", "NWest", "SWest", "NEast" or "SEast"
-- @return table: result table
function TurnSimulator.PlayerMove(state, direction)
    local allowed, reason, player = canPlayerAct(state)
    if not allowed then
        return makeResult(false, reason, false, {})
    end
    if not CombatSystem.CanMoveNow(player) then
        return makeResult(false, "Player cannot move (paralyzed)", false, {})
    end

    local cell = HexMovement.ValidateStep(state.map, player.col, player.row, direction)
    if not cell then
        return makeResult(false, "Invalid step in direction " .. tostring(direction), false, {})
    end
    if CombatSystem.GetLivingActorAt(state, cell.col, cell.row) ~= nil then
        return makeResult(false, "Destination tile is occupied", false, {})
    end

    player.col = cell.col
    player.row = cell.row
    local events = {
        {
            type = "moved",
            actorId = player.id,
            col = cell.col,
            row = cell.row,
            direction = direction,
            isPlayer = true,
        },
    }
    advanceNpcPhaseAndNextRound(state, events)
    processLoot(state, events)
    return makeResult(true, nil, true, events)
end

--- Performs a basic weapon attack by the player against a living enemy targetId.
-- Range is checked against the player's weapon minRange..maxRange (e.g. soldier rifle 4-5). Always consumes
-- the player's turn on success (even if the target evades or dies).
-- @param state table: simulation state
-- @param targetId number: actor id of the target enemy
-- @return table: result table
function TurnSimulator.PlayerBasicAttack(state, targetId)
    local allowed, reason, player = canPlayerAct(state)
    if not allowed then
        return makeResult(false, reason, false, {})
    end

    local target = targetId and state.actors[targetId] or nil
    local ok, err, events = CombatSystem.BasicAttack(state, player, target)
    if not ok then
        return makeResult(false, err, false, {})
    end

    advanceNpcPhaseAndNextRound(state, events)
    processLoot(state, events)
    return makeResult(true, nil, true, events)
end

--- Uses a player ability aimed at an actor targetId (for targetType == "self" the player is used instead).
-- @param state table: simulation state
-- @param abilityId string: ability id from the player's sheet
-- @param targetId number or nil: target actor id (ignored for self-targeted abilities)
-- @return table: result table (consumedTurn reflects UseAbility: false when toggling a sustain OFF)
function TurnSimulator.PlayerUseAbilityOnActor(state, abilityId, targetId)
    local allowed, reason, player = canPlayerAct(state)
    if not allowed then
        return makeResult(false, reason, false, {})
    end

    local target = targetId and state.actors[targetId] or nil
    local effectiveTargetId = targetId
    local def = Abilities[abilityId]
    if def and def.targetType == "self" then
        effectiveTargetId = player.id
    elseif target then
        effectiveTargetId = target.id
    end

    local ok, err, events, consumedTurn = CombatSystem.UseAbility(state, player, abilityId, { targetId = effectiveTargetId })
    if not ok then
        return makeResult(false, err, false, {})
    end

    if consumedTurn then
        advanceNpcPhaseAndNextRound(state, events)
    end
    processLoot(state, events)
    return makeResult(true, nil, consumedTurn, events)
end

--- Uses a player ability aimed at a hex cell (col, row).
-- For targetType == "target" abilities, resolves the living actor standing on (col, row) (rejected if none).
-- For targetType == "location" passes col/row. For targetType == "self" centers on the player.
-- @param state table: simulation state
-- @param abilityId string: ability id from the player's sheet
-- @param col number: target column
-- @param row number: target row
-- @return table: result table
function TurnSimulator.PlayerUseAbilityOnCell(state, abilityId, col, row)
    local allowed, reason, player = canPlayerAct(state)
    if not allowed then
        return makeResult(false, reason, false, {})
    end

    local def = Abilities[abilityId]
    local targetInfo = { col = col, row = row, targetId = nil }
    if def and def.targetType == "target" then
        local occupant = type(col) == "number" and type(row) == "number"
            and CombatSystem.GetLivingActorAt(state, col, row) or nil
        targetInfo.targetId = occupant and occupant.id or nil
    elseif def and def.targetType == "self" then
        targetInfo.targetId = player.id
    end

    local ok, err, events, consumedTurn = CombatSystem.UseAbility(state, player, abilityId, targetInfo)
    if not ok then
        return makeResult(false, err, false, {})
    end

    if consumedTurn then
        advanceNpcPhaseAndNextRound(state, events)
    end
    processLoot(state, events)
    return makeResult(true, nil, consumedTurn, events)
end

--- Ends the player's turn voluntarily and runs the NPC phase plus the next player turn start.
-- @param state table: simulation state
-- @return table: result table (always ok == true while in player phase and not gameOver)
function TurnSimulator.PlayerEndTurn(state)
    local allowed, reason, player = canPlayerAct(state)
    if not allowed then
        return makeResult(false, reason, false, {})
    end

    local events = {
        {
            type = "turnEnded",
            actorId = player.id,
            turnNumber = state.turnNumber,
        },
    }
    advanceNpcPhaseAndNextRound(state, events)
    processLoot(state, events)
    return makeResult(true, nil, true, events)
end

--- Equips an item from the player's inventory (free action: consumesTurn == false).
-- Rings auto-select ring1/ring2; armor uses the item slot or explicit slot parameter.
-- @param state table: simulation state
-- @param itemOrIndex table or number: item instance or inventory array index
-- @param slot string or nil: optional explicit slot ("ring1"/"ring2"/"head"/"body"/...)
-- @return table: result table
function TurnSimulator.PlayerEquipItem(state, itemOrIndex, slot)
    local allowed, reason, player = canPlayerAct(state)
    if not allowed then
        return makeResult(false, reason, false, {})
    end
    local item = type(itemOrIndex) == "table" and itemOrIndex
        or Inventory.ResolveItem(player.inventory, itemOrIndex)
    local itemId = item and (item.definitionId or item.id) or nil
    local itemName = item and item.name or nil
    local ok, err, resolvedSlot = ItemSystem.EquipItem(player, itemOrIndex, slot)
    if not ok then
        return makeResult(false, err, false, {})
    end
    local events = {
        {
            type = "itemEquipped",
            actorId = player.id,
            itemId = itemId,
            name = itemName,
            slot = resolvedSlot,
        },
    }
    return makeResult(true, nil, false, events)
end

--- Unequips the item in a slot back to the inventory (free action: consumesTurn == false).
-- @param state table: simulation state
-- @param slot string: equipment slot id
-- @return table: result table
function TurnSimulator.PlayerUnequipItem(state, slot)
    local allowed, reason, player = canPlayerAct(state)
    if not allowed then
        return makeResult(false, reason, false, {})
    end
    local ok, removed = ItemSystem.UnequipItem(player, slot)
    if not ok then
        return makeResult(false, "No item equipped in slot " .. tostring(slot), false, {})
    end
    local events = {
        {
            type = "itemUnequipped",
            actorId = player.id,
            itemId = removed.definitionId or removed.id,
            name = removed.name,
            slot = slot,
        },
    }
    return makeResult(true, nil, false, events)
end

--- Uses a consumable item on the player (potion, scroll, etc.); thrown items need a target cell.
-- Consumes a turn when the item effect requests it and then advances the NPC phase.
-- @param state table: simulation state
-- @param itemOrIndex table or number: item instance or inventory array index
-- @return table: result table
function TurnSimulator.PlayerUseItemOnSelf(state, itemOrIndex)
    local allowed, reason, player = canPlayerAct(state)
    if not allowed then
        return makeResult(false, reason, false, {})
    end
    local ok, err, events, consumedTurn = CombatSystem.UseItem(state, player, itemOrIndex, nil)
    if not ok then
        return makeResult(false, err, false, {})
    end
    if consumedTurn then
        advanceNpcPhaseAndNextRound(state, events)
    end
    processLoot(state, events)
    return makeResult(true, nil, consumedTurn, events)
end

--- Uses a thrown consumable/ammo item on a target hex cell.
-- @param state table: simulation state
-- @param itemOrIndex table or number: item instance or inventory array index
-- @param col number: target column
-- @param row number: target row
-- @return table: result table
function TurnSimulator.PlayerUseItemOnCell(state, itemOrIndex, col, row)
    local allowed, reason, player = canPlayerAct(state)
    if not allowed then
        return makeResult(false, reason, false, {})
    end
    local ok, err, events, consumedTurn = CombatSystem.UseItem(state, player, itemOrIndex, { col = col, row = row })
    if not ok then
        return makeResult(false, err, false, {})
    end
    if consumedTurn then
        advanceNpcPhaseAndNextRound(state, events)
    end
    processLoot(state, events)
    return makeResult(true, nil, consumedTurn, events)
end

--- Prioritize one ammunition stack for subsequent shots, without consuming a turn.
-- @param state table: current simulation
-- @param index number: inventory position of the desired stack
-- @return table: action result
function TurnSimulator.PlayerSelectAmmo(state, index)
    local allowed, reason, player = canPlayerAct(state)
    if not allowed then
        return makeResult(false, reason, false, {})
    end
    local item, position = Inventory.ResolveItem(player.inventory, index)
    if not item or item.type ~= "ammo" or not player.weapon.requiresAmmo
        or item.ammoType ~= ItemSystem.ResolveAmmoType(player.weapon) then
        return makeResult(false, "Incompatible ammunition", false, {})
    end
    local items = player.inventory.items
    for i = 1, position - 1 do
        if items[i].type == "ammo" and items[i].ammoType == item.ammoType then
            table.insert(items, i, table.remove(items, position))
            break
        end
    end
    return makeResult(true, nil, false, {
        { type = "ammoSelected", actorId = player.id, itemId = item.definitionId },
    })
end

--- Drops/removes units of an inventory item at no turn cost.
-- @param state table: simulation state
-- @param itemOrIndex table or number: item instance or inventory array index
-- @param count number or nil: units to drop (nil drops the whole stack/entry)
-- @return table: result table
function TurnSimulator.PlayerDropItem(state, itemOrIndex, count)
    local allowed, reason, player = canPlayerAct(state)
    if not allowed then
        return makeResult(false, reason, false, {})
    end
    local item = Inventory.ResolveItem(player.inventory, itemOrIndex)
    if item == nil then
        return makeResult(false, "Item is not in the character inventory", false, {})
    end
    local itemId = item.definitionId or item.id
    local itemName = item.name
    local ok, removed = Inventory.RemoveItem(player.inventory, item, count)
    if not ok then
        return makeResult(false, "Could not drop the requested item count", false, {})
    end
    -- Dropping the last unit of an equipped item clears its equipment slot automatically.
    local stillOwned = false
    for _, owned in ipairs(Inventory.GetItems(player.inventory)) do
        if owned == item then
            stillOwned = true
            break
        end
    end
    if not stillOwned and type(player.equipment) == "table" then
        for slot, equipped in pairs(player.equipment) do
            if equipped == item then
                player.equipment[slot] = nil
            end
        end
    end
    ItemSystem.RefreshCharacter(player)
    local events = {
        {
            type = "itemDropped",
            actorId = player.id,
            itemId = itemId,
            name = itemName,
            count = removed,
        },
    }
    return makeResult(true, nil, false, events)
end

return TurnSimulator
