-- Thin stateless wrappers around O3DE spawnable asset buses used by runtime components.
--
-- Configuration tables (data/NpcTypes.lua and data/Classes.lua) store human-friendly prefab
-- paths such as "Prefabs/npcs/NPC_Spiky.prefab" or product paths such as
-- "prefabs/npcs/npc_spiky.spawnable". AssetCatalogRequestBus resolves only product paths, so
-- NormalizeProductPath converts a source .prefab path into its compiled .spawnable product path
-- and ResolvePrefab creates a SpawnableScriptAssetRef from the catalog AssetId.
--
-- This module holds no state: every function is pure or a one-call bus wrapper and it is safe to
-- require from components (and from standalone Lua tests that stub the O3DE globals).

local SpawnableAsset = {}

--- Trims leading and trailing ASCII whitespace from a string.
-- @param text string: text to trim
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

--- Normalizes a configured prefab path into the product path stored in the asset catalog.
-- Accepts project-relative source paths (for example "Prefabs/npcs/NPC_Spiky.prefab",
-- case-insensitive and with either slash style) and product paths ("prefabs/npcs/npc_spiky.spawnable");
-- source ".prefab" extensions are converted to the compiled ".spawnable" product extension.
-- @param path string or nil: configured prefab path
-- @return string: lowercase product path relative to Cache/pc (empty when path is invalid/blank)
function SpawnableAsset.NormalizeProductPath(path)
    if type(path) ~= "string" then
        return ""
    end
    local normalized = trim(path)
    if normalized == "" then
        return ""
    end
    normalized = string.gsub(normalized, "\\", "/")
    normalized = string.gsub(normalized, "^/+", "")
    normalized = string.lower(normalized)
    -- Allow users to copy paths from Cache/pc or asset hints with the platform prefix.
    normalized = string.gsub(normalized, "^cache/pc/", "")
    normalized = string.gsub(normalized, "^pc/", "")
    if string.sub(normalized, -7) == ".prefab" then
        normalized = string.sub(normalized, 1, -8) .. ".spawnable"
    end
    return normalized
end

--- Resolves a configured prefab path to a SpawnableScriptAssetRef via the asset catalog.
-- Never uses pcall to hide errors: missing buses or invalid assets return nil plus a reason string
-- so the caller can log a single Debug.Warning and use its fallback.
-- @param path string: source .prefab path or product .spawnable path relative to the project
-- @return userdata or nil: valid SpawnableScriptAssetRef, or nil when resolution failed
-- @return string: normalized product path attempted in the catalog (may be empty)
-- @return string or nil: failure reason when the returned ref is nil
function SpawnableAsset.ResolvePrefab(path)
    local productPath = SpawnableAsset.NormalizeProductPath(path)
    if productPath == "" then
        return nil, productPath, "prefab path is empty or not a string"
    end
    if AssetCatalogRequestBus == nil or AssetCatalogRequestBus.Broadcast == nil
        or AssetCatalogRequestBus.Broadcast.GetAssetIdByPath == nil then
        return nil, productPath, "AssetCatalogRequestBus.GetAssetIdByPath is unavailable"
    end
    if Uuid == nil then
        return nil, productPath, "Uuid is unavailable"
    end
    if SpawnableScriptAssetRef == nil then
        return nil, productPath, "SpawnableScriptAssetRef is unavailable"
    end

    local assetId = AssetCatalogRequestBus.Broadcast.GetAssetIdByPath(productPath, Uuid(), false)
    if assetId == nil then
        return nil, productPath, "asset was not found in the catalog (run Asset Processor first)"
    end

    local ref = SpawnableScriptAssetRef()
    if ref == nil then
        return nil, productPath, "could not create SpawnableScriptAssetRef"
    end
    if ref.SetAssetId == nil then
        return nil, productPath, "SpawnableScriptAssetRef.SetAssetId is unavailable"
    end
    ref:SetAssetId(assetId)
    if ref.IsValid == nil or not ref:IsValid() then
        return nil, productPath, "catalog returned an invalid asset id"
    end
    return ref, productPath, nil
end

--- Returns true when a prefab asset reference looks usable for CreateSpawnTicket.
-- Plain Lua stub tables without an IsValid method are accepted so tests and fallback properties
-- keep working; real SpawnableScriptAssetRef values are checked with IsValid().
-- @param asset any: SpawnableScriptAssetRef userdata (or test table) to check
-- @return boolean: true when non-nil and IsValid() is not false
function SpawnableAsset.IsAssetRefValid(asset)
    if asset == nil then
        return false
    end
    if asset.IsValid ~= nil and not asset:IsValid() then
        return false
    end
    return true
end

--- Resolves the root game entity of a spawned prefab entity list.
-- Prefab spawns deliver the prefab ContainerEntity followed by its entities; the root child is the
-- entity whose parent is in the list but whose grandparent is outside it (ContainerEntity's parent
-- is the spawn parent outside the list, and deeper Model children have both parent and grandparent
-- in the list). Falls back to the second (or first) valid entity when TransformBus cannot be used.
-- @param entityList userdata or table or nil: reflected EntityId vector or a test array
-- @return EntityId or nil: resolved root child entity (or best fallback), nil when list is empty
-- @return boolean: true when the parent-hierarchy query was unavailable and a positional fallback was used
function SpawnableAsset.ResolveRootEntity(entityList)
    if entityList == nil then
        return nil, false
    end

    local entities = {}
    -- O3DE maps Lua indices 1..#entityList to vector::at(0..size-1).
    -- ipairs probes size+1 for nil, which asserts in native code instead.
    for index = 1, #entityList do
        local entity = entityList[index]
        if isValidEntity(entity) then
            entities[#entities + 1] = entity
        end
    end
    if #entities == 0 then
        return nil, false
    end
    if #entities == 1 then
        return entities[1], false
    end

    if TransformBus ~= nil and TransformBus.Event ~= nil and TransformBus.Event.GetParentId ~= nil then
        local inList = {}
        local parents = {}
        for _, entity in ipairs(entities) do
            local key = tostring(entity)
            inList[key] = true
            parents[key] = TransformBus.Event.GetParentId(entity)
        end

        local candidates = {}
        for _, entity in ipairs(entities) do
            local parent = parents[tostring(entity)]
            if isValidEntity(parent) and inList[tostring(parent)] then
                local grandParent = TransformBus.Event.GetParentId(parent)
                if not (isValidEntity(grandParent) and inList[tostring(grandParent)]) then
                    candidates[#candidates + 1] = entity
                end
            end
        end

        if #candidates == 1 then
            return candidates[1], false
        end
    end

    return entities[2] or entities[1], true
end

return SpawnableAsset
