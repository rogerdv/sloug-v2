-- Deterministic random stream (MINSTD linear congruential generator).
-- Each stream owns its state, so it never touches the global math.random.
local Rng = {}
Rng.__index = Rng

local MODULUS = 2147483647
local MULTIPLIER = 48271

--- Creates a new stream.
-- @param seed number: any integer; equal seeds produce equal sequences
-- @return table: the stream
function Rng.New(seed)
    local stream = setmetatable({ state = math.floor(seed or 1) % (MODULUS - 1) + 1 }, Rng)
    -- Discard the first values: close seeds start with similar outputs.
    for _ = 1, 4 do
        stream:Next()
    end
    return stream
end

--- Combines integers into a seed. It is not linear, so neighboring inputs
-- (adjacent maps) produce unrelated results. All products stay below 2^53.
-- @param ... number: integers, negative ones included
-- @return number: integer in [0, 2147483647)
function Rng.Hash(...)
    local hash = 1
    for _, value in ipairs({ ... }) do
        hash = (hash + math.floor(value)) % MODULUS
        hash = (hash * (hash % 65521 + 1) + 12345) % MODULUS
        hash = (hash * MULTIPLIER) % MODULUS
    end
    return hash
end

--- Advances the stream.
-- @return number: value in [0, 1)
function Rng:Next()
    self.state = (self.state * MULTIPLIER) % MODULUS
    return (self.state - 1) / (MODULUS - 1)
end

--- Random integer.
-- @param min number: lowest value, inclusive
-- @param max number: highest value, inclusive
-- @return number
function Rng:Int(min, max)
    return min + math.floor(self:Next() * (max - min + 1))
end

--- Random test.
-- @param probability number: chance in [0, 1]
-- @return boolean: true with that chance
function Rng:Chance(probability)
    return self:Next() < probability
end

return Rng
