# AGENTS.md

## Project Overview
This is an O3DE (Open 3D Engine) project. All gameplay logic and scripting are written exclusively in Lua and ScriptCanvas. Do not introduce C++ source files.



## Language Rules
- Use Lua only. No C++, no C#, no Python, no JavaScript, no TypeScript.
- Do not create or modify `.cpp`, `.h`, `.cs`, or `.py` files.
- Script Canvas assets are off-limits unless explicitly requested by a human.
- ScriptEvents assets (`.scriptevents`) are off-limits unless explicitly requested by a human. When a change needs a new bus or method, describe it (name, address type, method signatures) and ask a human to add it in the Asset Editor.
- Markdown documentation files (`.md`) may be created and edited.
- Comment all the functions, including parameters, and the code when relevant. Comment in english
## Code Layers
The Lua code is split into two kinds of files. Keep them separate.

| Layer | Folders | What it is |
| --- | --- | --- |
| Pure modules | `Scripts/sim/`, `Scripts/data/`, `Scripts/Utils/`, `Scripts/Globals/` | Plain Lua libraries and data tables, loaded with `require`. They must not call any O3DE API (no buses, `EntityId`, `Vector3`, `Debug`, ...), so they stay loadable and testable with a standalone Lua interpreter. Exception: thin, stateless bus wrappers in `Scripts/Globals/` (e.g. `MapEvents.lua`). |
| Components | Scripts attached to entities (`GameDirector.lua`, `PlayerController.lua`, `view/ActorView.lua`, ...) | O3DE Lua components. They talk to each other **only** through EBuses / ScriptEvents. |

- The simulation is deterministic: use `sim/Rng.lua` streams, never `math.random` or `math.randomseed` (the Lua VM, and its global RNG, is shared by every script in the game).
- Iterate actors through `state.actorOrder`, never with `pairs()`, wherever order affects results.

## Communication Architecture
All communication between components must use O3DE's EBus system.

### Required Patterns
- **Request Bus**: Use `SomeComponentRequestBus.Event.SomeFunction(...)` to call into a component.
- **Notification Bus**: Use `SomeComponentNotificationBus.Connect(handler, busId)` in `OnActivate` and `Disconnect()` in `OnDeactivate` to receive events.
- **Broadcast buses**: Use `SomeBus.Broadcast.SomeFunction(...)` when addressing all listeners.
- **Entity targeting**: Pass `self.entityId` or a `Properties`-provided `EntityId` as the bus ID when communicating with another entity.
- **Address events to their target**: when an event concerns a single entity (an actor view, a character), use a ScriptEvent with `EntityId` address type and `.Event(entityId, ...)`. Do not broadcast to every listener and filter by id in the handler.
- **Spawned entities**: bind runtime-spawned prefabs from the spawner's `SpawnableScriptNotificationsBus` `OnSpawn(ticket, entityList)` callback by sending a request to the spawned root entity (e.g. `ActorViewRequests.Event.BindActor(entityId, actorId)`). Do not use queues or polling to match spawns with data.

### ScriptEvents Conventions
- The bus name inside the asset must match the file name (`MapEvents.scriptevents` -> `MapEvents`).
- Use only primitive parameter and return types (number, bool, string, `EntityId`, `Vector3`). Lua tables cannot cross a ScriptEvent: send fields or ids instead.
- Every component that uses a ScriptEvent must reference its asset in a `ScriptEventsAssetRef` property, so the bus is registered before activation.
- Before calling a method from Lua, make sure it exists in the asset. A missing method must never be skipped silently (see Error Handling).


### Prohibited Patterns
- Do not use global variables (`_G.X`, `rawset(_G, ...)`), shared Lua tables, or direct table references to communicate between components.
- Do not keep mutable state in a `require`d module. Modules shared through `require` are a single instance for the whole game, so their state leaks between components and levels.
- `require` is allowed only for pure modules and stateless bus wrappers. Do not use it to reach another component's instance or data.
- Do not use hardcoded entity lookups (by name or by walking the hierarchy) when an `EntityId` property or a bus can provide the entity.
- Do not use `Debug.Log` as a communication mechanism between scripts.
- Do not write to `self.Properties` at runtime. Copy values into fields of `self` in `OnActivate`.

### Lifecycle Discipline
- Connect to EBuses in `OnActivate`.
- Disconnect from EBuses in `OnDeactivate` and set handlers to `nil`. This includes `TickBus`, input handlers and per-spawn handlers.
- Do not leave stale handlers connected after deactivation.
- Do not connect handlers you do not implement callbacks for.
- Use `TickBus` only for per-frame work (movement, timers, input smoothing). Do not poll for state that can arrive as an event; disconnect the tick as soon as it is no longer needed.

## Configuration
- Each configuration value has one source. Shared map values (`TILE_SIZE`, `HEIGHT_STEP`, `MAP_SEED`, ...) come from `Globals/MapConfig.lua` or from `MapEvents`; do not duplicate them as component `Properties`.
- Use `Properties` for per-entity, designer-tunable values only, and give every property a `description`.

## Error Handling
- Do not wrap bus calls in `pcall` just to hide failures. If a call can legitimately fail (asset still loading), log it once with `Debug.Warning` and handle the fallback explicitly.
- Validate `EntityId` properties with `:IsValid()` in `OnActivate` and log a warning when a required one is missing.
- Use `Debug.Warning` / `Debug.Error` for problems and `Debug.Log` only for temporary diagnostics.


## Script Structure
Every Lua component script must follow this shape:

```lua
local MyScript = {
    Properties = {
        -- property definitions here
    }
}

function MyScript:OnActivate()
    -- connect to EBuses here
end

function MyScript:OnDeactivate()
    -- disconnect from EBuses here
end

return MyScript
```

Every pure module returns a table of functions and constants and has no side effects at load time:

```lua
local MyModule = {}

function MyModule.DoSomething(state, ...)
    -- no O3DE calls, no globals, no module-level mutable state
end

return MyModule
```
