-- Run from the project root with Lua 5.3 or later.
local Sim = require("Assets.Scripts.sim.TurnSimulator")
local Generator = require("Assets.Scripts.sim.RectMapGenerator")
local config = require("Assets.Scripts.Globals.MapConfig")
local decorations = require("Assets.Scripts.data.Decorations")

--- Mark enemies defeated without involving combat rolls.
-- @param state table: current test encounter
local function clearEnemies(state)
    for _, id in ipairs(state.actorOrder) do
        if id ~= state.playerId then
            state.actors[id].alive = false
        end
    end
end

local state = Sim.CreateState({ waves = true })
local waves = state.waves
assert(waves.number == 1 and waves.total >= 8 and waves.total <= 10)
assert(#state.actorOrder == 1 + waves.size)
for wave = 2, waves.total do
    clearEnemies(state)
    for step = 1, 5 do
        local result = Sim.PlayerEndTurn(state)
        assert(result.ok)
        local count = 0
        for _, event in ipairs(result.events) do
            if event.type == "npcSpawned" then
                count = count + 1
                local npc = state.actors[event.actorId]
                local cell = Generator.GetCell(state.map, npc.col, npc.row)
                assert(cell.walkable and not cell.exit)
                assert(Sim.GetActorAt(state, npc.col, npc.row) == npc)
            end
        end
        assert(count == (step == 5 and waves.size or 0))
    end
    assert(waves.number == wave and not waves.bossId)
end
Sim.UpdateWaves(state, {})
assert(not waves.bossId)
clearEnemies(state)
assert(Sim.PlayerEndTurn(state).ok)
assert(state.actors[waves.bossId].isBoss)
clearEnemies(state)
assert(Sim.PlayerEndTurn(state).ok and #state.actorOrder == waves.size * waves.total + 2)

local revisit = Sim.CreateState({ waves = true })
assert(revisit.waves.number == 1 and revisit.waves.total == waves.total)
assert(revisit.actors[2].col == state.actors[2].col and revisit.actors[2].row == state.actors[2].row)
local large = setmetatable({ MAP_WIDTH = 60 }, { __index = config })
local map = Generator.Generate(large, decorations, 1, 0)
local nextMap = Sim.CreateState({ waves = true, map = map })
assert(nextMap.waves.size == 3 and nextMap.waves.total >= 12 and nextMap.waves.total <= 15)
assert(#Sim.CreateState({ waves = true, roster = {} }).actorOrder == 1)
print("NPC wave tests passed")
