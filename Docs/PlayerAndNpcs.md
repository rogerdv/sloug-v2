# Jugador y NPCs (`Player and NPCs.txt`)

Este documento describe la implementación del jugador con clase (`classId` de `data/Classes.lua`) y de los NPCs con tipo (`npcType` de `data/NpcTypes.lua`, sin clase y con niveles exactos de habilidad), su integración con `AbilitySystem`, `GameDirector`, las vistas/prefabs, el input y `Levels/Game/Game.prefab`, incluyendo el viaje entre mapas.

> **Pendiente manual para el humano (solo en Asset Editor):** `Assets/ScriptEvents/PlayerEvents.scriptevents` y `Assets/ScriptEvents/ActorEvents.scriptevents` ya existen y están compilados en `Cache/pc`, y los cuatro prefabs (`Prefabs/npcs/NPC_*.prefab`, `Prefabs/players/Player_*.prefab`) ya tienen su `.spawnable`. Quedan dos correcciones dentro de los `.scriptevents` (el agente no puede editar `.scriptevents`): en `PlayerEvents.scriptevents` hay un método llamado `mapX` (sin parámetros) que debe llamarse **`EndTurnRequest`** (sin parámetros), y en `ActorEvents.scriptevents` el parámetro 3 de `ActorStats` se llama `maxHP` y conviene renombrarlo a **`maxHp`** (Lua pasa por posición, así que el nombre no rompe la llamada). Tras guardar en Asset Editor, dejar que Asset Processor recompile. Detalles en [Pasos manuales pendientes](#pasos-manuales-pendientes-para-el-humano).

---

## 1. Arquitectura

### Capas puras (Lua sin estado, datos y envoltorios de buses)

Los módulos de `Assets/Scripts/sim/`, `Assets/Scripts/data/` y `Assets/Scripts/Utils/` no llaman a ninguna API de O3DE (sin buses, `EntityId`, `Vector3` ni `Debug`), no guardan estado mutable a nivel de módulo y devuelven tablas de funciones/constantes. En `Assets/Scripts/Globals/` viven constantes (`MapConfig.lua`) y, como excepción permitida por `AGENTS.md`, envoltorios finos y **stateless** de buses (`MapEvents.lua`, `SpawnableAsset.lua`): no guardan estado mutable a nivel de módulo y `SpawnableAsset.ResolvePrefab`/`ResolveRootEntity` solo usan el catálogo/`TransformBus` en la llamada, por lo que el resto de sus funciones son puras y testeables sin motor. Todos se cargan con `require` y los módulos de `sim/`/`data/` son los dueños de todas las reglas numéricas y del estado de combate.

| Módulo | Responsabilidad |
| --- | --- |
| `data/Classes.lua` | Definición de las 5 clases de jugador (`id`, `prefab`, `baseAttributes`, `defaultWeapon`, `startingAbilities`, `unlockableAbilities`) y `Classes.Progression` (costes de XP, puntos por nivel, topes en `0` = sin límite). |
| `data/NpcTypes.lua` | Definición de tipos de NPC (`spiky`, `mindkicker`): `startingLevel`, `xpReward`, `baseAttributes`, `weapon`, `abilities` exactas, `prefab`, rangos de IA. |
| `Globals/SpawnableAsset.lua` | Módulo puro/stateless (sin estado mutable) con la normalización de rutas de prefab (`NormalizeProductPath`), resolución de `SpawnableScriptAssetRef` por catálogo (`ResolvePrefab`), validación de refs (`IsAssetRefValid`) y resolución de la entidad raíz de un spawn (`ResolveRootEntity`). Sus funciones que usan buses son envoltorios finos de una sola llamada. |
| `data/Abilities.lua` / `data/DamageTypes.lua` | Definiciones de habilidades (`kind`, `targetType`, costes, `effects`, rangos) y tipos de daño (`Physical`, `Mental`, `Magic`, ...). |
| `sim/CharacterStats.lua` | Fichas de personaje (`CreatePlayer`, `CreateNpc`), recálculo de derivados (`Recalculate`), puntos de atributo/habilidad (`SpendAttributePoint`, `SpendAbilityPoint`), XP y niveles (`GetXpForNextLevel`, `GetXpToNextLevel`, `GrantExperience`). |
| `sim/AbilitySystem.lua` | Creación de hojas de habilidad (`CreateForAbilitySet`), niveles (`GrantLevels`), escalado sin overflow (`ScaleValue`), desbloqueo/mejora (`UnlockAbility`/`ImproveAbility`), lista de habilidades de clase (`GetClassAbilityIds`) y modificadores pasivos (`GetPassiveModifiers`). |
| `sim/CombatSystem.lua` | Resolución de ataques, daño, resistencias, evasión, estados y barreras. |
| `sim/TurnSimulator.lua` | Estado completo de simulación por turnos (`CreateState`), acciones del jugador (`Player*`), turno de la IA de NPCs y eventos ordenados resultantes. |
| `sim/HexMovement.lua` / `sim/RectMapGenerator.lua` | Validación de pasos hexagonales, vecinos, distancia y generación determinista del mapa por `(mapX, mapY)`. |
| `sim/Rng.lua` | Streams de números pseudoaleatorios deterministas. Nunca se usa `math.random` ni `math.randomseed`. |
| `Utils/GridCoordinates.lua` / `Globals/MapConfig.lua` | Conversión celda hexagonal ↔ mundo y constantes compartidas (`TILE_SIZE`, `HEIGHT_STEP`, `TILE_TOP`, `MAP_SEED`). |

### Componentes (O3DE Lua, comunicación exclusivamente por buses)

Los componentes cumplen `AGENTS.md`:

- Nunca se comunican llamando a métodos de otro componente ni compartiendo tablas por `require`: solo usan `ScriptEvents` (`PlayerEvents`, `ActorEvents`, `MapEvents`), `InputEventNotificationBus`, `TransformBus`, `TickBus` y buses de spawn de O3DE (`SpawnableScriptNotificationsBus` + `SpawnableScriptMediator`).
- Nunca escriben en `self.Properties` en tiempo de ejecución: copian los valores a campos de `self` en `OnActivate`.
- Conectan los buses en `OnActivate` y desconectan **todos** los handlers en `OnDeactivate` (`TickBus` incluido; el tick solo permanece conectado mientras hay movimiento activo o trabajo por frame).
- Antes de llamar a cualquier método de `PlayerEvents` o `ActorEvents` comprueban que el global del bus no es `nil`, que `Bus.Event` (o `Bus.Connect`) existe y que el método concreto `Bus.Event[methodName] ~= nil`. Si falta, emiten `Debug.Warning` **una sola vez** por clave (`WarnOnce`) y degradan sin errores Lua. No usan `pcall` para ocultar fallos.
- Validan `EntityId` con `:IsValid()` antes de usarlos en buses.

| Componente | Archivo | Entidad donde está asignado | Rol |
| --- | --- | --- | --- |
| `GameDirector` | `Assets/Scripts/GameDirector.lua` | `GameDirector` (`Entity_[2000000000001]`, hijo de `ContainerEntity` en `Levels/Game/Game.prefab`) | Dueño único de la simulación (`TurnSimulator.CreateState`). Conecta `PlayerEvents` en `self.entityId` para recibir peticiones del jugador. Crea las fichas (`playerClass` para el jugador; `npcType` para cada NPC), posiciona spawns, resuelve `NpcTypes[npcType].prefab` por catálogo (con `SpawnableAsset`) y spawnea prefabs NPC con `SpawnableScriptMediator`, ejecuta turnos/acciones/XP, despawnea NPCs muertos y envía `ActorEvents`. No conecta `MapEvents`. |
| `PlayerController` | `Assets/Scripts/PlayerController.lua` | `Player` (`Entity_[14996888164760]` en `Levels/Game/Game.prefab`) | Vista/control del jugador. Lee input y envía `PlayerEvents` al `gameDirectorEntity` (`PlayerEvents.Event.M(gameDirectorEntity, ...)`). Conecta `ActorEvents` en `self.entityId` para recibir `BindActor`, pasos, daño, muerte, stats, turnos y rechazos, y mantener la selección local de enemigos/habilidad. Resuelve `Classes[classId].prefab` con `SpawnableAsset` y lo spawnea como hijo visual, desactivando el `ModelEntity` de respaldo. Gestiona `TryEnterMap` vía `MapEvents.Broadcast.LoadMap`. Tiene modo local de respaldo si faltan los buses. |
| `NpcController` | `Assets/Scripts/NpcController.lua` | Raíz hija de cada prefab NPC (la entidad con `NpcController`, no `ContainerEntity` ni `Model`) | Vista de un NPC. Conecta `ActorEvents` en `self.entityId` e implementa **los 8 callbacks** del bus: `BindActor` y `ActorStepped` mueven la vista, `ActorDamaged` es informativo y `ActorDied` detiene el paso en curso; `ActorStats`, `TurnStarted`, `ActionRejected` y `ActorRegistered` son no-ops para que cualquier evento dirigido a su `EntityId` tenga función Lua (un callback ausente provoca `Callback bound to invalid function (nil)`). Interpola el paso hexagonal en `TickBus` (que desconecta al terminar) y orienta el modelo; opcionalmente escribe el parámetro `WalkParameter` en un `AnimGraphComponent` local si `HasWalkAnimation = true`. |

Flujo general de mensajes:

```text
Teclado / mando
      |  (InputEventNotificationBus: "North", "Attack", "CastAbility", ...)
      v
PlayerController --PlayerEvents.Event.M(gameDirectorEntity, ...)--> GameDirector
      ^                                                                  |
      |  ActorEvents.Event.M(playerEntity, ...)                          | TurnSimulator (puro)
      |  (BindActor, ActorStepped, ActorDamaged, ActorDied,               v
      |   ActorStats, TurnStarted, ActionRejected, ActorRegistered)   Spawns / Despawns NPC
      |                                                                  |
      |         ActorEvents.Event.M(npcRootEntity, ...)                  |
      +<------------------------- (copias a PlayerEntity) ----------------+
                               v
                          NpcController (todos los ActorEvents; BindActor/ActorStepped/ActorDamaged/ActorDied activos)

Viaje entre mapas:
PlayerController --MapEvents.Broadcast.LoadMap(mapX, mapY)--> MapSpawner (dueño del mapa visible)
PlayerController --PlayerEvents.Event.MapEntered(gameDirectorEntity, mapX, mapY, col, row)--> GameDirector
```

### Propiedades (`Properties`) de cada componente

Todas las propiedades tienen `description` en el código y se copian a campos `self.*` en `OnActivate`.

**`GameDirector`:**

| Propiedad | Valor en `Game.prefab` | Descripción |
| --- | --- | --- |
| `PlayerEntity` | `Entity_[14996888164760]` (`Player`) | Entidad del jugador que recibe los eventos dirigidos al jugador (`ActorEvents`). |
| `PlayerClassId` | `"mage"` | `classId` de `Classes` con el que se crea el jugador en la simulación (si no existe en `Classes`, avisa con `WarnOnce` y usa `"mage"`). |
| `PlayerEventsAsset` | Preasignado (`PlayerEvents.scriptevents`) | `ScriptEventsAssetRef` para registrar `PlayerEvents` antes de `OnActivate`. |
| `ActorEventsAsset` | Preasignado (`ActorEvents.scriptevents`) | `ScriptEventsAssetRef` para registrar `ActorEvents` antes de `OnActivate`. |
| `SpikyPrefab` | `prefabs/npcs/npc_spiky.spawnable` (`subId` 1330693206) | **Fallback legacy**: `SpawnableScriptAssetRef` de respaldo para `spiky` cuando `NpcTypes.spiky.prefab` está vacío o no se puede resolver en el catálogo. Con la ruta configurada se usa el prefab resuelto desde `NpcTypes.lua`. |
| `MindkickerPrefab` | `prefabs/npcs/npc_mindkicker.spawnable` (`subId` 158633928) | **Fallback legacy**: `SpawnableScriptAssetRef` de respaldo para `mindkicker` cuando `NpcTypes.mindkicker.prefab` está vacío o no se puede resolver en el catálogo. |
| `SpikyCount` | `4` | Número de Spiky spawneados por mapa. |
| `MindkickerCount` | `2` | Número de Mindkicker spawneados por mapa. |
| `MinSpawnDistance` | `5` | Distancia hexagonal mínima respecto a la celda inicial para el spawn inicial de NPCs. |
| `Seed` | `12345` | Semilla determinista de la simulación (streams `sim/Rng.lua`). |

**`PlayerController`:**

| Propiedad | Valor en `Game.prefab` | Descripción |
| --- | --- | --- |
| `GameDirectorEntity` | `Entity_[2000000000001]` (`GameDirector`) | Entidad que ejecuta `GameDirector`; requerida para `directorMode`. |
| `ClassId` | `"mage"` | `classId` usado para construir la hotbar por defecto cuando `AbilityHotbar` está vacía y para elegir el prefab visual `Classes[classId].prefab` (ver sección 4). Debe coincidir con `PlayerClassId` de `GameDirector`. |
| `AbilityHotbar` | `""` | Lista CSV opcional de `abilityId` (`"fireball, arcane_shield"`). Si está vacía o no contiene ids válidos, usa las habilidades activas/sostenidas de `ClassId`. |
| `PlayerEventsAsset` / `ActorEventsAsset` | Preasignados | `ScriptEventsAssetRef` de ambos buses. |
| `MapEventsAsset` | `MapEvents.scriptevents` (ya existente) | `ScriptEventsAssetRef` de `MapEvents` (ya existía en el proyecto). |
| `ModelEntity` | Modelo hijo del jugador (ya existente) | Entidad hija con `Actor`/`AnimGraph` donde se escribe el parámetro de caminata `"Move"`. Es el **modelo de respaldo**: si `Classes[classId].prefab` se resuelve y spawnea con éxito, se desactiva con `GameEntityContextRequestBus.Broadcast.DeactivateGameEntity` y el nuevo root visual pasa a ser el objetivo de la animación; si la ruta está vacía o falla, se conserva este `ModelEntity`. |
| `StepDuration` | `0.6` | Segundos de interpolación por hexágono. |
| `ModelYawOffset` | `0.0` | Rotación extra en grados sobre Z para alinear el forward del modelo. |
| `JoystickDeadZone` | `0.35` | Dead zone radial del stick izquierdo. |
| `JoystickSettleDelay` | `0.06` | Segundos que una dirección del stick debe mantenerse antes de disparar paso. |
| `JoystickHysteresisDeg` | `14.0` | Margen angular en grados para cambiar de sector del stick. |

**`NpcController` (en la raíz hija de cada prefab NPC):**

| Propiedad | Valor en prefabs | Descripción |
| --- | --- | --- |
| `ActorEventsAsset` | Preasignado (`ActorEvents.scriptevents`) | `ScriptEventsAssetRef` para registrar `ActorEvents` antes de `OnActivate`. |
| `StepDuration` | `0.6` | Segundos de interpolación por hexágono. |
| `ModelYawOffset` | `0.0` | Rotación extra en grados sobre Z. |
| `HasWalkAnimation` | `false` | Si es `true`, anima el parámetro booleano `WalkParameter` del `AnimGraphComponent` de esa misma entidad al caminar. |
| `WalkParameter` | `"Move"` | Nombre del parámetro del `AnimGraph` usado cuando `HasWalkAnimation` es `true`. |

---

## 2. Reglas del jugador (`classId`)

El jugador tiene **clase** (`classId` en `Classes.List`: `"soldier"`, `"mage"`, `"monk"`, `"priest"`, `"illusionist"`), `kind = "player"`, `isPlayer = true`, `faction = "player"`. No hay razas: las únicas claves de atributos base son las **cuatro cadenas en minúscula**:

- `"strength"` (fuerza, abreviada `Str` en las fórmulas)
- `"dexterity"` (destreza, `Dex`) — **no existe `"agility"`**
- `"intelligence"` (inteligencia, `Int`)
- `"constitution"` (constitución, `Con`)

### Clases disponibles (`data/Classes.lua`)

| `classId` | Nombre | Str | Dex | Int | Con | Habilidades iniciales (nivel 1) | Desbloqueables (nivel 0) | Arma por defecto | `prefab` visual |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `soldier` | Soldier | 12 | 10 | 6 | 12 | `firearms`, `heavy_armor` | `bayonet`, `burst`, `headshot` | Rifle: daño 14 `Physical`, rango 4–5 (`firearms`) | `"Prefabs/players/Player_Soldier.prefab"` |
| `mage` | Mage | 6 | 9 | 13 | 8 | `fireball`, `wands` | `arcane_shield`, `red_ring_of_death`, `light_armor` | Varita: daño 8 `Magic`, rango 1–3 (`wands`) | `"Prefabs/players/Player_Mage.prefab"` |
| `monk` | Monk | 11 | 11 | 9 | 11 | `meditative_punch`, `close_quarter_combat` | `energetic_aura`, `project_energy`, `iron_skin`, `balanced_mind`, `light_armor` | Mano vacía: daño 8 `Physical`, rango 1 (`bareHand`) | `""` (conserva `ModelEntity`) |
| `priest` | Priest | 9 | 8 | 11 | 10 | `versatile_blessing`, `hammer_of_god` | `light_armor`, `wands` | Varita: daño 8 `Magic`, rango 1–3 (`wands`) | `""` (conserva `ModelEntity`) |
| `illusionist` | Illusionist | 7 | 11 | 12 | 8 | `magic_arrow`, `wands` | `color_explosion`, `paralize`, `light_armor` | Varita: daño 8 `Magic`, rango 1–3 (`wands`) | `""` (conserva `ModelEntity`) |

Cada clase tiene un campo `prefab` (documentado con comentarios extensos en la cabecera de `data/Classes.lua`): es una **cadena pura** con la ruta del prefab visual de esa clase. Se recomienda escribir la ruta fuente relativa al proyecto tal como aparece en el Asset Browser/Explorador, por ejemplo `"Prefabs/players/Player_Mage.prefab"`; también se acepta la ruta producto compilada relativa a `Cache/pc`, por ejemplo `"prefabs/players/player_mage.spawnable"`. El campo vacío `""` significa "sin prefab visual, conservar `ModelEntity`" y no emite avisos. Para añadir una clase nueva con avatar propio basta con crear el `.prefab` (jerarquía `ContainerEntity` → raíz hija con `Actor`/`AnimGraph` y parámetro booleano `"Move"`) y poner su ruta en `prefab`; no hace falta duplicar la ruta en `Game.prefab`.

Valores iniciales del jugador al crear la ficha (`CharacterStats.CreatePlayer`):

- `sheet.level = 1`, `sheet.attributePoints = 0`, `sheet.abilityPoints = 1` (`startingAbilityPoints = 1` en `Classes.Progression`).
- `sheet.levels` contiene las habilidades iniciales a nivel 1 y las desbloqueables a nivel 0.
- `xp = 0`, munición (`ammo`) inicial `999` (`CharacterStats.DEFAULT_PLAYER_AMMO`).
- Ejemplo `mage` nivel 1: `maxHp = 52`, `maxEnergy = 39`, `maxWeight = 120`, `evasionChance = 0.09` (9 %), `mentalResist = 13`.

### Estadísticas derivadas (`CharacterStats.Recalculate`)

Se recalculan desde cero cada vez que cambian atributos base, estados modificadores o pasivas (nunca acumulan error ni se desbordan). Sea `eff` el atributo efectivo tras modificadores temporales:

| Derivado | Fórmula exacta | Notas |
| --- | --- | --- |
| `maxHp` | `max(1, floor(Con * 5 + Str * 2))` | Mínimo 1. En la primera llamada rellena `hp = maxHp`; después, si `hp > 0`, ajusta `hp = min(maxHp, max(1, hp + (maxHpNuevo - maxHpViejo)))`. |
| `hpRegen` | `Con / 2` | Regeneración por turno (puede ser fraccionaria: la fracción se acumula en `hpRegenAcc`). |
| `maxEnergy` | `max(0, floor(Int * 3))` | Energía máxima. En la primera llamada rellena `energy = maxEnergy`; después ajusta `energy = min(maxEnergy, max(0, energy + (maxEnergyNuevo - maxEnergyViejo)))`. |
| `energyRegen` | `Int / 3` | Regeneración por turno (fracción acumulada en `energyRegenAcc`). |
| `maxWeight` (`maxCarryWeight`) | `floor(Str * 20)` | Peso máximo transportable. |
| `evasionChance` | `clamp(Dex * 0.01, 0, 0.5)` | +1 % por punto de `Dex`, con **tope de 0.5 (50 %)**. |
| `mentalResistFromInt` | `clamp(Int * 1.0, 0, 100)` | Resistencia mental procedente de `Int`. |
| `mentalResist` | `clamp(mentalResistFromInt + passiveMental, 0, 100)` | **Tope 100 con pasivas incluidas.** `passiveMental = GetPassiveModifiers(sheet).resistances.Mental`. |
| `meleeBonus` | `floor(Str * 0.5)` | Bonus de daño cuerpo a cuerpo (`MELEE_STR_SCALE = 0.5`). |
| `spellBonus` | `floor(Int * 0.5)` | Bonus de daño mágico (`SPELL_INT_SCALE = 0.5`). |
| `castBonusPercent` | `max(0, Dex * 0.25)` | `+%` de daño en habilidades lanzadas por punto de Destreza (`DEX_CAST_PERCENT_PER_POINT = 0.25`). |

Sobre las pasivas de resistencia (`AbilitySystem.ScaleValue` con `scaleMode = "percent"` calcula `base * (1 + (perLevel / 100) * (level - 1))`, es decir, `perLevel` es un porcentaje **del valor base** por nivel por encima del 1, no puntos porcentuales planos):

- `balanced_mind` (monje): efecto `resistance` sobre `damageTypes = { "Mental" }` con `base = 15`, `perLevel = 3`, `scaleMode = "percent"` → nivel 1: **15** de resistencia Mental; nivel 2: `15 * 1.03 = 15.45`, etc.
- `iron_skin` (monje): efecto `resistance` sobre `{ "Physical", "Fire", "Ice", "Lightning", "Magic", "Divine", "Nil", "Poison", "Acid", "Meditative" }` (`base = 8`, `perLevel = 2`, `scaleMode = "percent"`). **No incluye `"Mental"`**, por lo que `iron_skin` nunca reduce el daño Mental ni suma a `mentalResist`.

### Progresión, XP y niveles sin límite

`Classes.Progression`:

- `xpBase = 50`, `xpLinear = 25`, `xpQuadratic = 2`, `maxCharacterLevel = 0` (**sin nivel máximo**, niveles superiores a 150 totalmente soportados).
- `maxAbilityLevel = 0` (**nivel de habilidad sin límite**; el escalado lineal `ScaleValue` usa números en punto flotante de Lua para no hacer wrap-around por encima de nivel 150).
- `attributePointsPerLevel = 1`, `abilityPointsPerLevel = 1`, `unlockCost = 1`, `levelUpCost = 1`.

Reglas exactas (`CharacterStats`):

- XP necesaria para pasar del nivel `L` al `L + 1` (`GetXpForNextLevel(L)`):

  ```text
  cost(L) = xpBase + xpLinear*(L - 1) + xpQuadratic*(L - 1)^2
          = 50 + 25*(L - 1) + 2*(L - 1)^2
  ```

  Ejemplos: `L = 1 -> 50`, `L = 2 -> 77`, `L = 3 -> 108`, `L = 4 -> 143`, `L = 10 -> 437`. `n = L - 1` se calcula como `double` de Lua, así que nunca hay overflow entero por niveles altos.

- `char.xp` es la **XP acumulada hacia el siguiente nivel** (no un total histórico). `GetXpToNextLevel(char)` devuelve `max(0, cost(level) - char.xp)`.
- Al matar NPCs, el jugador recibe `xpReward` del `npcType` (**25** por `spiky`, **40** por `mindkicker`) a través de `TurnSimulator` → `CharacterStats.GrantExperience`.
- `GrantExperience(char, amount)` suma `amount` a `char.xp` y entra en un bucle que, mientras `char.xp >= cost(currentLevel)`, descuenta `cost(currentLevel)`, incrementa `currentLevel` y sigue comprobando. Es decir, **el overflow de XP se conserva y puede encadenar varios niveles seguidos con una sola muerte**. Tras el bucle llama una única vez a `AbilitySystem.GrantLevels(sheet, levelsGained)`, que sube `sheet.level` y suma `+1` punto de atributo y `+1` punto de habilidad por nivel ganado, sin alterar los niveles de habilidad ya aprendidos.
- Gasto de puntos (acciones gratuitas: no consumen turno, `consumedTurn = false` en la simulación):
  - Atributo: `SpendAttributePoint(char, attributeKey)` exige que `attributeKey` sea `"strength"`, `"dexterity"`, `"intelligence"` o `"constitution"` y que quede al menos 1 `attributePoint`. Resta 1 punto, incrementa `baseAttributes[attributeKey]` en 1 y llama a `Recalculate`.
  - Habilidad: `SpendAbilityPoint(char, abilityId)` desbloquea una habilidad de la clase de nivel 0 a nivel 1 (`unlockCost = 1`) o mejora una ya aprendida de `L` a `L + 1` (`levelUpCost = 1`) dentro de las reglas de `AbilitySystem`. Una acción rechazada devuelve `false, reason` y llega al jugador como `ActionRejected(reason)`.

---

## 3. Reglas de los NPCs (`npcType`, sin clase)

Los NPCs **no tienen clase**: `classId = nil`, `npcType` en `"spiky"` o `"mindkicker"` (`NpcTypes.List`), `kind = "npc"`, `isPlayer = false`, `faction = "enemy"`.

Creación en `CharacterStats.CreateNpc({ npcType = ..., id = ... })`:

1. Construye `sheet` con `AbilitySystem.CreateForAbilitySet(typeDef.abilities, 0)`: `sheet.levels` contiene **únicamente** las habilidades listadas en `NpcTypes` y exactamente a su nivel declarado (ninguna otra clave, ninguna habilidad a nivel 0 de sobra).
2. Si `startingLevel > 1` (caso `mindkicker` con `startingLevel = 2`), aplica `AbilitySystem.GrantLevels(sheet, startingLevel - 1)` para fijar `sheet.level` al nivel de spawn y acto seguido fuerza `sheet.attributePoints = 0` y `sheet.abilityPoints = 0`, porque las estadísticas y habilidades del NPC vienen fijadas por `NpcTypes` y no por una bolsa de puntos.
3. `char.classId = nil`, `char.npcType = npcType`, `char.xpReward = typeDef.xpReward`, copia `baseAttributes` y `weapon` por instancia (las tablas de `NpcTypes` son de solo lectura) y llama a `Recalculate`.

Valores exactos:

| Propiedad | `spiky` (`NPC_Spiky`) | `mindkicker` (`NPC_Mindkicker`) |
| --- | --- | --- |
| `npcType` | `"spiky"` | `"mindkicker"` |
| `classId` | `nil` | `nil` |
| `sheet.level` (`startingLevel`) | `1` | `2` |
| `sheet.levels` (niveles exactos) | `{ bayonet = 1 }` | `{ paralize = 1, color_explosion = 1, project_energy = 1 }` |
| `attributePoints` / `abilityPoints` iniciales | `0` / `0` | `0` / `0` |
| `xpReward` (XP que gana el jugador al matarlo) | `25` | `40` |
| `baseAttributes` (`strength`, `dexterity`, `intelligence`, `constitution`) | `11`, `8`, `4`, `10` | `7`, `9`, `12`, `8` |
| `maxHp` resultante | `72` (`10*5 + 11*2`) | `54` (`8*5 + 7*2`) |
| `maxEnergy` resultante | `12` (`4*3`) | `36` (`12*3`) |
| `hpRegen` / `energyRegen` | `5` / `1.333...` | `4` / `4` |
| `evasionChance` | `0.08` (8 %) | `0.09` (9 %) |
| Arma (`weapon`) | `family = "spines"`, `damageScope = "bareHand"`, daño 10 `Physical`, rango 1–1, `requiresAmmo = false` | `family = "bareHand"`, `damageScope = "bareHand"` (head kick / patada mental), daño 8 `Mental`, rango 1–1, `requiresAmmo = false` |
| `ammo` inicial | `100` (`CharacterStats.DEFAULT_NPC_AMMO`; el ataque básico de NPC gasta 0) | `100` (`CharacterStats.DEFAULT_NPC_AMMO`; el ataque básico de NPC gasta 0) |
| `aggroRange` | `8` hexágonos | `8` hexágonos |
| `preferredRange` (distancia que prefiere mantener) | `1` (cuerpo a cuerpo) | `2` (lanza `project_energy` a 2 hexágonos y usa `paralize` / `color_explosion` según alcance) |
| `prefab` | `"Prefabs/npcs/NPC_Spiky.prefab"` | `"Prefabs/npcs/NPC_Mindkicker.prefab"` |

Cada tipo de NPC tiene un campo `prefab` (documentado en la cabecera de `data/NpcTypes.lua`) con la ruta del prefab a spawnear. Se recomienda la ruta fuente relativa al proyecto (`"Prefabs/npcs/NPC_Spiky.prefab"`); también se acepta la ruta producto relativa a `Cache/pc` (`"prefabs/npcs/npc_spiky.spawnable"`). Mayúsculas/minúsculas y `/` o `\` son indiferentes. Si el campo está vacío, `GameDirector` usa silenciosamente la propiedad legacy `SpikyPrefab`/`MindkickerPrefab`; si la ruta no vacía no se puede resolver en el catálogo, avisa una vez con `WarnOnce` y cae también a la propiedad legacy. Al añadir otro `npcType` con prefab propio basta con declarar `prefab` en `NpcTypes.lua` (y el tipo correspondiente en `TurnSimulator`/roster).

En cada mapa `GameDirector` construye el roster `{ { npcType = "spiky", count = SpikyCount }, { npcType = "mindkicker", count = MindkickerCount } }` (por defecto **4 Spiky + 2 Mindkicker**) y llama a `TurnSimulator.CreateState` con `playerClass = PlayerClassId` (`"mage"`), `seed = Seed` (`12345`), el mapa de `(mapX, mapY)` y `minSpawnDistance = MinSpawnDistance` (`5`). Los actores se iteran siempre por `state.actorOrder` (nunca con `pairs()` cuando el orden afecta al resultado).

---

## 4. Prefabs, resolución de rutas y spawning en runtime

### Jerarquía de los prefabs (jugador y NPCs)

Los `.prefab` de O3DE guardan la entidad contenedora del prefab en la clave top-level `"ContainerEntity"` y el resto de entidades en `"Entities"`. El parentesco se define en el campo `"Parent Entity"` del `TransformComponent` de cada entidad (en el archivo vale `"ContainerEntity"` o el `Id` de la entidad padre; tras el spawn se resuelve a `EntityId` reales).

#### Prefabs del jugador (`Prefabs/players/`, 2 niveles)

Archivos: `Player_Mage.prefab` (clase `mage`) y `Player_Soldier.prefab` (clase `soldier`).

```text
ContainerEntity                                   [top-level "ContainerEntity"; Id = "ContainerEntity"; Name = "Player_Mage" | "Player_Soldier"; Parent Entity = ""]
└── Raíz hija / visual                            [Id = "Entity_[2300000000001]" (Mage) | "Entity_[2400000000001]" (Soldier); mismo Name que el prefab; Parent Entity = "ContainerEntity"]
```

- **`ContainerEntity`**: nodo contenedor del prefab (`EditorPrefabComponent`, `EditorEntitySortComponent` con `Child Entity Order = [<id de la raíz hija>]` y componentes editor estándar). **No** tiene scripts, malla, `Actor` ni `AnimGraph`.
- **Raíz hija (visual)**: única entidad con render del prefab. Lleva `EditorActorComponent` (modelo `mage-rig.actor` / `soldier-rig.actor`), `EditorAnimGraphComponent` (`MageAnim`/`MageMotions` o `SoldierAnim`/`SoldierMotions`, con `ParameterDefaults` del booleano `"Move"`, id `4013832056`) y `EditorMaterialComponent` (slot `material_0`, `materialSlotStableId` `4120846353`). **No** tiene `NpcController` ni ningún script: el jugador es la entidad persistente `Player` de `Game.prefab`.
- Los prefabs de jugador **no** se colocan a mano en el nivel: `PlayerController:StartClassVisualSpawn()` los spawnea como hijos de `Player` cuando `Classes[classId].prefab` tiene ruta. La raíz hija es la que se convierte en `self.modelEntity` para escribir el parámetro `"Move"`.

#### Prefabs de NPC (`Prefabs/npcs/`, 3 niveles)

Archivos: `NPC_Spiky.prefab` (tipo `spiky`) y `NPC_Mindkicker.prefab` (tipo `mindkicker`).

```text
ContainerEntity                                   [top-level "ContainerEntity"; Id = "ContainerEntity"; Name = "NPC_Spiky" | "NPC_Mindkicker"; Parent Entity = ""]
└── Raíz hija / controlador                       [Id = "Entity_[2100000000001]" (Spiky) | "Entity_[2200000000001]" (Mindkicker); mismo Name que el prefab; Parent Entity = "ContainerEntity"]
    └── Model                                     [Id = "Entity_[2100000000002]" (Spiky) | "Entity_[2200000000002]" (Mindkicker); Name = "Model"; Parent Entity = <id de la raíz hija>]
```

- **`ContainerEntity`**: contenedor del prefab con componentes editor estándar (`EditorPrefabComponent`, `EditorEntitySortComponent` con `Child Entity Order = [<id de la raíz hija>]`, etc.). **No** tiene `NpcController` ni componentes de render.
- **Raíz hija (entidad de juego del NPC)**: lleva `ScriptEditorComponent` con `NpcController.lua` y `ActorEventsAsset` preasignado; es la entidad que recibe `BindActor`, `ActorStepped`, `ActorDamaged` y `ActorDied`, la que se registra con `ActorRegistered` y a la que `GameDirector` mueve con `TransformBus`. Su `TransformComponent` no es estático y no tiene `Transform Data`, de modo que puede moverse en runtime.
- **`Model`**: visual del NPC. En Spiky es `AZ::Render::EditorMeshComponent` (`spiky.fbx.azmodel`); en Mindkicker es `EditorActorComponent` (`mindkicker.actor`). No tiene `NpcController`, script, collider ni `AnimGraph`.

#### Jerarquía resultante en runtime

Al spawnear, `SpawnAndParentAndTransform` cuelga el `ContainerEntity` del prefab de la entidad padre que se indica; el `ContainerEntity` y la raíz hija se crean como entidades hijas reales, y `SpawnableAsset.ResolveRootEntity` elige la **raíz hija** (su padre, `ContainerEntity`, está en `entityList`, pero su abuelo, la entidad padre del spawn, no lo está). Esta regla sirve igual para los prefabs de jugador (2 niveles) y los de NPC (3 niveles).

```text
Nivel Game (ContainerEntity de Levels/Game/Game.prefab)
├── Player (Entity_[14996888164760], PlayerController, ClassId = "mage")
│   ├── Model (Entity_[16503288172410], ModelEntity de respaldo)
│   │   └── … (avatar Mage original; queda desactivado si el prefab de clase se spawnea con éxito)
│   └── [spawn de Classes[classId].prefab; padre = Player]
│       └── ContainerEntity (Name = "Player_Mage" | "Player_Soldier")
│           └── Raíz hija (mismo Name; Actor + AnimGraph + Material) ← self.modelEntity
└── GameDirector (Entity_[2000000000001], GameDirector)
    └── [un spawn por NPC vivo; padre = GameDirector]
        └── ContainerEntity (Name = "NPC_Spiky" | "NPC_Mindkicker")
            └── Raíz hija (mismo Name; NpcController) ← actorIdToEntity[actorId]
                └── Model (visual: mesh de Spiky o Actor de Mindkicker)
```

- **Jugador:** la entidad persistente es `Player` (la que tiene `PlayerController`, input y la que viaja entre mapas); el prefab de clase solo aporta el avatar visual y se cuelga debajo. Si `Classes[classId].prefab` está vacío o falla su resolución/spawn, se conserva activo el `ModelEntity` de `Game.prefab` y no se crea el contenedor del prefab de clase. El `Despawn(ticket)` de ese ticket elimina el `ContainerEntity` y la raíz hija visuales.
- **NPCs:** `GameDirector` es el padre de todos los `ContainerEntity` de NPC. La lógica y la animación viven en la raíz hija (`NpcController`), no en el `ContainerEntity` ni en `Model`. Al morir un NPC, `Despawn(ticket)` elimina las **3 entidades** del ticket (`ContainerEntity`, raíz hija y `Model`).
- **Importante para combate:** los `EntityId` que se envían en `ActorEvents` (`BindActor`, `ActorStepped`, `ActorDamaged`, `ActorDied`, `ActorRegistered`) y que `PlayerController` usa para seleccionar objetivos son los de la **raíz hija** de cada NPC (no el `ContainerEntity` ni `Model`); en el jugador son el de la entidad `Player`.

Los detalles de componentes, GUIDs y `subId` de cada prefab están en las subsecciones siguientes.

### Configuración de rutas de prefab (`Classes.lua` / `NpcTypes.lua`)

Las rutas de prefab se configuran **solo** en las tablas puras `data/` (son strings, sin API de O3DE) y los componentes las resuelven en runtime con `Assets/Scripts/Globals/SpawnableAsset.lua`:

| Tabla | Campo | Valor por defecto | Consumidor runtime |
| --- | --- | --- | --- |
| `Classes[classId]` (`data/Classes.lua`) | `prefab` | `soldier` → `"Prefabs/players/Player_Soldier.prefab"`; `mage` → `"Prefabs/players/Player_Mage.prefab"`; `monk`/`priest`/`illusionist` → `""` | `PlayerController:StartClassVisualSpawn()` |
| `NpcTypes[npcType]` (`data/NpcTypes.lua`) | `prefab` | `spiky` → `"Prefabs/npcs/NPC_Spiky.prefab"`; `mindkicker` → `"Prefabs/npcs/NPC_Mindkicker.prefab"` | `GameDirector:ResolveConfiguredNpcPrefab()` / `GetPrefabAssetForType()` |

Cómo proporcionar las rutas:

- **Forma preferida (ruta fuente):** ruta relativa a la raíz del proyecto tal como se ve en Asset Browser/Explorador, terminada en `.prefab` (p. ej. `Prefabs/npcs/NPC_Spiky.prefab`). El archivo debe estar guardado en el proyecto y procesado por **Asset Processor** para que exista su producto `.spawnable`.
- **Forma alternativa (ruta producto):** ruta relativa a `Cache/pc` del asset compilado, terminada en `.spawnable` (p. ej. `prefabs/npcs/npc_spiky.spawnable`, el `assetHint` del Inspector).
- `SpawnableAsset.NormalizeProductPath(path)` admite ambas: recorta espacios, convierte `\` en `/`, quita `/` iniciales, pasa a minúsculas, elimina los prefijos `cache/pc/` o `pc/` y sustituye el sufijo `.prefab` por `.spawnable`. Vacío, `nil` o no-string devuelve `""`.
- `SpawnableAsset.ResolvePrefab(path)` llama a `AssetCatalogRequestBus.Broadcast.GetAssetIdByPath(productPath, Uuid(), false)`, crea un `SpawnableScriptAssetRef()`, le aplica `SetAssetId(assetId)` y comprueba `IsValid()`. Devuelve `(ref, productPath, reason)`; **nunca usa `pcall`** para ocultar errores: si falta el bus/`Uuid`/constructor, el asset no está en el catálogo o el id es inválido devuelve `nil` y un motivo legible para que el componente emita un único `Debug.Warning`.
- **`GameDirector`:** si `NpcTypes[npcType].prefab` no está vacío, `ResolveConfiguredNpcPrefab(npcType)` resuelve la ruta y guarda la ref en `self.resolvedNpcPrefabs[npcType]` (cuando tiene éxito, una sola consulta al catálogo por tipo aunque se spawneen varios NPCs del mismo tipo). Si falla, no cachea el fallo (se reintenta en cada spawn) pero `WarnOnce("NpcPrefab." .. npcType, ...)` avisa una sola vez, devuelve `nil`, y `GetPrefabAssetForType` cae a la propiedad legacy `SpikyPrefab`/`MindkickerPrefab` (o `nil` para tipos desconocidos). Si el campo está vacío, no consulta el catálogo ni avisa: usa directamente la propiedad legacy.
- **`PlayerController`:** si `Classes[classId].prefab` no está vacío, `StartClassVisualSpawn()` resuelve la ref, crea ticket y handler `OnSpawn` por ticket **antes** de `SpawnAndParentAndTransform(ticket, self.entityId, ...)`. En `OnClassVisualSpawn` desconecta el handler, resuelve la entidad raíz con `SpawnableAsset.ResolveRootEntity(entityList)`, desactiva el `ModelEntity` de respaldo con `GameEntityContextRequestBus.Broadcast.DeactivateGameEntity(oldModel)`, apunta `self.modelEntity = rootEntity` y reaplica `SetWalking(true)` si hay un paso en curso. `OnDeactivate` desconecta el handler pendiente y llama a `mediator:Despawn(ticket)`. Si la ruta está vacía no hace nada (conserva `ModelEntity`); si falta un bus/API, la resolución falla, el ticket falla o el root es inválido, emite `WarnOnce` y conserva `ModelEntity` activo (la ref del ticket pendiente se limpia y no queda ningún handler colgado).

### Estructura de los prefabs NPC (`Prefabs/npcs/`)

Archivos creados: `Prefabs/npcs/NPC_Spiky.prefab` y `Prefabs/npcs/NPC_Mindkicker.prefab`. En el formato JSON `.prefab` de O3DE, la entidad contenedora se guarda en la clave top-level `"ContainerEntity"` y el resto en `"Entities"`, con el parentezco dentro de `TransformComponent` (`"Parent Entity"`). La jerarquía resultante en runtime tiene **3 niveles**:

```text
ContainerEntity                      (top-level "ContainerEntity" en el JSON; Id = "ContainerEntity"; Name = "NPC_Spiky" o "NPC_Mindkicker")
└── Raíz hija (mismo Name)           (Id "Entity_[2100000000001]" en Spiky, "Entity_[2200000000001]" en Mindkicker; Parent Entity = "ContainerEntity")
    └── Model                        (Id "Entity_[2100000000002]" / "Entity_[2200000000002]"; Name = "Model"; Parent Entity = raíz hija)
```

Detalles por nivel:

1. **`ContainerEntity`**:
   - `Name` = `"NPC_Spiky"` / `"NPC_Mindkicker"`, `Id` = `"ContainerEntity"`, `Parent Entity` = `""`.
   - Tiene `EditorPrefabComponent` y `EditorEntitySortComponent` con `Child Entity Order = [<id de la raíz hija>]`, más el resto de componentes editor estándar (`EditorDisabledCompositionComponent`, `EditorEntityIconComponent`, `EditorInspectorComponent`, `EditorLockComponent`, `EditorOnlyEntityComponent`, `EditorPendingCompositionComponent`, `EditorVisibilityComponent`, `TransformComponent`), igual que `Door.prefab`.
   - **No** lleva `NpcController` ni componentes de render.
2. **Raíz hija (entidad de juego del NPC)**:
   - `Parent Entity` = `"ContainerEntity"`. Es la entidad a la que `GameDirector` envía `BindActor` y `ActorStepped` y la que se registra en `PlayerEntity` mediante `ActorRegistered`.
   - Lleva `ScriptEditorComponent` con `NpcController.lua` (`guid {7E232874-3460-5B46-9D68-AD3947C1C332}`, `subId` 1, `assetHint` `"assets/scripts/npccontroller.luac"`). Propiedades ordenadas alfabéticamente por `name`: `HasWalkAnimation` (`false`), `ModelYawOffset` (`0.0`), `StepDuration` (`0.6`), `WalkParameter` (`"Move"`) y `ActorEventsAsset` (preasignado).
   - `TransformComponent` **sin** `IsStatic` y **sin** `Transform Data` (para que pueda moverse en runtime). `Child Entity Order = [<id de Model>]`.
   - Sin colliders ni rigid bodies.
3. **`Model`**:
   - `Name` = `"Model"`, `Parent Entity` = id de la raíz hija.
   - Spiky: `AZ::Render::EditorMeshComponent` (`guid {4E4C3529-D617-5580-9475-EE32CF206941}`, `subId` 280577733, `assetHint` `"assets/models/npcs/spiky/spiky.fbx.azmodel"`).
   - Mindkicker: `EditorActorComponent` (`guid {9C41E8FD-50D9-5890-A3EE-D7D8DE1BCA11}`, `subId` 175307466, `assetHint` `"assets/models/npcs/mindkicker/mindkicker.actor"`, `loadBehavior` `"QueueLoad"`, `AttachmentTarget` `""`).
   - Sin colliders, rigidbody, materiales extra, tags ni `AnimGraph`.

En `Game.prefab`, `GameDirector.SpikyPrefab` y `GameDirector.MindkickerPrefab` usan el mismo formato `AzFramework::Scripts::SpawnableScriptAssetRef` que `MapSpawner` (`Exit`, `Grass`, etc.) y quedan como **fallback legacy** cuando `NpcTypes[npcType].prefab` está vacío o no se puede resolver. Los `subId` son los que genera Asset Processor (`struct.unpack("<I", sha1(stem + ".spawnable")[:4])`, verificado contra `Grass.spawnable` y `HexagonTileGreen.spawnable`):

- `NPC_Spiky` → `subId` **1330693206**, `assetHint` `"prefabs/npcs/npc_spiky.spawnable"`, `guid` `{60308730-48F8-5CEF-8E52-3D1E9583BDEE}`.
- `NPC_Mindkicker` → `subId` **158633928**, `assetHint` `"prefabs/npcs/npc_mindkicker.spawnable"`, `guid` `{593E8F82-84A7-5C45-AD5B-F68CDD963A0B}`.

Ambos productos `.spawnable` de NPC ya están compilados en `Cache/pc` y presentes en `Cache/assetdb.sqlite` (gracias a ellos la ruta `NpcTypes.*.prefab` resuelve en runtime; si faltara el producto, se usaría el fallback legacy anterior).

### Prefabs visuales del jugador (`Prefabs/players/`)

Archivos creados: `Prefabs/players/Player_Mage.prefab` (referenciado por `Classes.mage.prefab`) y `Prefabs/players/Player_Soldier.prefab` (referenciado por `Classes.soldier.prefab`). No tienen `NpcController` ni lógica: son solo el avatar visual. Formato JSON `.prefab` con `"ContainerEntity"` y `"Entities"`; la jerarquía es de **2 niveles**:

```text
ContainerEntity                  (top-level; Name = "Player_Mage" / "Player_Soldier")
└── Raíz hija (mismo Name)        (EditorActorComponent + EditorAnimGraphComponent + EditorMaterialComponent)
```

- El prefab se spawnea con `SpawnAndParentAndTransform(ticket, playerEntity, Vector3(0,0,0), Vector3(0,0,0), 1.0)`, es decir, como **hijo de la entidad `Player` persistente** (que conserva `PlayerController`, input y posición), no como sustituto de `Player`. La raíz hija se convierte en el `self.modelEntity` de `PlayerController` para el parámetro `"Move"` del `AnimGraph`, y el `ModelEntity` antiguo de `Game.prefab` se desactiva con `GameEntityContextRequestBus.Broadcast.DeactivateGameEntity(oldModel)` para que no queden dos avatares visibles a la vez.
- Componentes de la raíz hija (mismo patrón que el `Model` original de `Game.prefab`):
  - **Mage:** `EditorActorComponent` (`guid {9939E7DF-1C36-5DD4-8C72-25BAD2942AB9}`, `subId` 3760364100, `assetHint` `"assets/models/characters/mage/mage-rig.actor"`), `EditorAnimGraphComponent` (`AnimGraphAsset` `{E7D4C58C-AF3F-5CCF-8921-2D4DEA74FF2C}` `"assets/models/characters/mage/mageanim.animgraph"`, `MotionSetAsset` `{63A1BBC0-4A25-5E6E-BACA-C39AF26F69A0}` `"assets/models/characters/mage/magemotions.motionset"`, `ActiveMotionSetName = "MageMotions"`, `ParameterDefaults` con booleano `"Move"` id `4013832056`), `EditorMaterialComponent` (slot `materialSlotStableId` **4120846353**, material `{69E0C17A-8D62-5BB4-ADDF-249DB09FDCE9}` `"assets/models/characters/mage/mage-rig_material_0.azmaterial"`).
  - **Soldier:** `EditorActorComponent` (`{709CF89B-1FF5-50BD-BA8C-091D99D86F68}`, `subId` 4058662927, `"assets/models/characters/soldier/soldier-rig.actor"`), `EditorAnimGraphComponent` (`AnimGraphAsset` `{2AA144AE-F194-5CEF-87D8-4F5DD610A8A0}` `"assets/models/characters/soldier/soldieranim.animgraph"`, `MotionSetAsset` `{C3D0FFD7-0CC3-55EB-A697-8E55617FEDB1}` `"assets/models/characters/soldier/soldiermotions.motionset"`, `ActiveMotionSetName = "SoldierMotions"`, mismo parámetro `"Move"`), `EditorMaterialComponent` (slot `materialSlotStableId` **4120846353**, material `{CD5B5A86-2AF9-574B-8B37-32D56FB429FC}` `"assets/models/characters/soldier/soldier-rig_material_0.azmaterial"`).
- Los `.prefab` ya están compilados por Asset Processor: `prefabs/players/player_mage.spawnable` y `prefabs/players/player_soldier.spawnable` existen en `Cache/pc` y en el catálogo. Si en algún momento faltara el `.spawnable`, `PlayerController` avisa una vez (`ClassPrefab.<classId>`) y conserva el `ModelEntity` de `Game.prefab` sin errores Lua; las clases con `prefab = ""` (`monk`, `priest`, `illusionist`) conservan `ModelEntity` silenciosamente.

### Ciclo de spawn y despawns (`GameDirector`)

- `GameDirector` crea en `OnActivate` `self.mediator = SpawnableScriptMediator()`. No hay colas de emparejamiento ni polling para emparejar spawns con datos: cada spawn usa su propio ticket.
- Para cada NPC de la simulación (`SpawnNpc`):
  1. Obtiene el `SpawnableScriptAssetRef` con `GetPrefabAssetForType(npc.npcType)`: primero intenta `ResolveConfiguredNpcPrefab(npc.npcType)` con `NpcTypes[npcType].prefab` (cacheado en `self.resolvedNpcPrefabs[npcType]`); si el campo está vacío o la resolución falló, cae a `SpikyPrefab`/`MindkickerPrefab`. Comprueba `SpawnableAsset.IsAssetRefValid(asset)` (acepta `nil`→inválido y refs con o sin `IsValid`), avisa una vez si falta (`Prefab.<npcType>`) y crea un ticket con `mediator:CreateSpawnTicket(asset)`.
  2. Conecta un handler **específico de ese ticket** en `SpawnableScriptNotificationsBus.Connect(handlerTable, ticketId)` **antes** de pedir el spawn, guardado en `self.spawnHandlers[ticketId]` con el `mapGeneration` actual (para ignorar spawns obsoletos de un mapa anterior).
  3. Llama a `mediator:SpawnAndParentAndTransform(ticket, self.entityId, position, ...)`. Cuando llega `OnSpawn(spawnTicket, entityList)`: 
     - Desconecta inmediatamente ese handler del bus y lo borra de `self.spawnHandlers`.
     - Verifica que el ticket sigue vigente para el mapa actual; si es obsoleto, llama a `mediator:Despawn(spawnTicket)` y sale.
     - Resuelve `rootEntity = self:ResolveNpcRootEntity(entityList)` (la entidad que lleva `NpcController`).
     - Coloca `rootEntity` en la posición de mundo de su celda (`TransformBus.Event.SetWorldTranslation`) y su rotación inicial (`SetWorldRotation`).
     - Guarda las tablas de correspondencia `actorId ↔ EntityId` y `npcTickets[actorId]`.
     - Envía `ActorEvents.BindActor(rootEntity, npc.id, false, npc.col, npc.row, self.mapX, self.mapY)` (el primer argumento tras el nombre del método es el **bus ID**, es decir `rootEntity`).
     - Envía `ActorEvents.ActorRegistered(playerEntity, npc.id, rootEntity, true, npc.col, npc.row)` a `PlayerEntity`.
- **`entityList` tiene 3 entidades** (`ContainerEntity`, raíz hija y `Model`). **`ResolveNpcRootEntity`**:
  - Filtra `entityList` quedándose solo con `EntityId` válidos (`:IsValid()`). Si queda 1, la devuelve.
  - Con `TransformBus.Event.GetParentId` construye `inList` y el mapa `parents`. Elige como candidata a la entidad `ent` cuyo `parent` está en `entityList` pero cuyo `grandParent` **no** está en `entityList` (o no es válido):
    - `ContainerEntity` queda descartado porque su padre es externo al prefab (la entidad padre del spawn, que no está en `entityList`).
    - `Model` queda descartado porque su padre (raíz hija) **y** su abuelo (`ContainerEntity`) están ambos en `entityList`.
    - La raíz hija cumple exactamente la condición (padre = `ContainerEntity` dentro de la lista; abuelo = fuera de la lista).
  - Si `TransformBus` o `GetParentId` no están disponibles o el candidato no es único, emite `WarnOnce` y usa el fallback `entities[2] or entities[1]`. La resolución normal no depende del orden de `entityList`.
- **Al morir un NPC** (`HandleSimulationEvents`, evento `"died"` con `not char.isPlayer`): primero envía `ActorDied` a la entidad del NPC y la copia a `PlayerEntity`, limpia los mapas `actorIdToEntity`/`entityToActorId`/`npcTickets` y llama a `mediator:Despawn(ticket)`. **`Despawn(ticket)` despawnea el ticket completo**, es decir las 3 entidades del prefab (`ContainerEntity`, raíz hija y `Model`) de una sola vez. El jugador recibe la XP en el mismo resultado de simulación y `HandleResult` envía después el `ActorStats` actualizado.
- **Al cambiar de mapa o desactivarse**: `DespawnAllTickets()` llama a `mediator:Despawn(ticket)` de todos los tickets vivos y desconecta cualquier `SpawnableScriptNotificationsBus` pendiente. `OnDeactivate` desconecta además `PlayerEvents` (`playerEventsHandler`), el tick de sync inicial (`syncTickHandler`) y deja todos los handlers y referencias en `nil`.

---

## 5. Buses ScriptEvents: especificación exacta para Asset Editor

Los dos archivos **ya existen** en `Assets/ScriptEvents/` y están compilados en `Cache/pc/assets/scriptevents/` (`playerevents.scriptevents` y `actorevents.scriptevents`), con el GUID y `assetHint` que ya están referenciados en los `.prefab` (`SourceGuid` = SHA1 de la ruta en minúsculas con bits UUIDv5; fórmula verificada contra 22/22 fuentes de `Cache/assetdb.sqlite`). **No deben editarse como texto/XML a mano**; cualquier corrección se hace en **Asset Editor**. Correcciones detectadas en el contenido actual: en `PlayerEvents` el método `mapX` (0 parámetros) debe llamarse `EndTurnRequest`; en `ActorEvents` el parámetro 3 de `ActorStats` se llama `maxHP` y conviene renombrarlo a `maxHp` (sin efecto en Lua, que pasa argumentos por posición).

| Bus | Ruta exacta del archivo | Estado | Nombre interno (`Name`) | `SourceGuid` esperado (`assetId.guid`) | `assetHint` |
| --- | --- | --- | --- | --- | --- |
| `PlayerEvents` | `Assets/ScriptEvents/PlayerEvents.scriptevents` | **Existe y compilado** (corregir `mapX` → `EndTurnRequest` en Asset Editor) | `PlayerEvents` | `{679A0A08-5E8C-54AD-8623-0DBD960261B3}` | `assets/scriptevents/playerevents.scriptevents` |
| `ActorEvents` | `Assets/ScriptEvents/ActorEvents.scriptevents` | **Existe y compilado** (renombrar `ActorStats.maxHP` → `maxHp`, opcional/cosmético) | `ActorEvents` | `{599E76F7-F03C-5A6E-9FD7-138F82AA8F5E}` | `assets/scriptevents/actorevents.scriptevents` |

### Configuración general común a ambos buses

En el panel superior del Asset Editor (propiedades del `ScriptEvent` / definición del bus):

| Campo en Asset Editor | Valor que hay que poner | UUID de tipo correspondiente |
| --- | --- | --- |
| **Name** (nombre interno del bus) | Igual al nombre del archivo sin extensión: `PlayerEvents` o `ActorEvents` | String |
| **Category** | `Script Events` (valor por defecto, igual que `MapEvents`) | String |
| **Address Type** | **`Entity Id`** (elegir literalmente `Entity Id` en el desplegable) | `{6383F1D3-BB27-4E6B-A49A-6409B2059EAA}` |

Cómo se traduce `Address Type = Entity Id` a Lua y a los métodos:

- El bus usa política `EBusAddressPolicy::ById` con dirección `AZ::EntityId`.
- Al llamar desde Lua, el **primer argumento después de `.Event.Metodo`** es el **EntityId destino (bus ID)**, **no** un parámetro del método:
  `PlayerEvents.Event.MoveRequest(gameDirectorEntity, "North")` → entrega a los handlers conectados en `gameDirectorEntity` el único parámetro `direction = "North"`.
- Al escuchar desde Lua, se pasa el `EntityId` en el segundo argumento de `Connect`:
  `PlayerEvents.Connect(handlerTable, self.entityId)` (en `GameDirector`) y `ActorEvents.Connect(handlerTable, self.entityId)` (en `PlayerController` y `NpcController`).
- En cada handler de `handlerTable` la firma Lua recibe `(handler, param1, param2, ...)` (el primer parámetro es la tabla del handler; en el código se escriben callbacks `function(handler, ...)` con `@param handler table`).

**Return Type de TODOS los métodos de ambos buses: `None`** (aparece en el desplegable como `None`, sin retorno / `void`, UUID `{C0F1AFAD-5CB3-450E-B0F5-ADB5D46B0E22}`).

UUIDs de los tipos de parámetro en Asset Editor (en Lua todos los números viajan como `number`, por lo que enteros como `actorId`, `col`, `xp` o `turnNumber` usan `Number`):

| Nombre que aparece en el desplegable de Type | Tipo Lua / C++ | UUID |
| --- | --- | --- |
| `Number` | `number` (`double` en ScriptEvents) | `{110C4B14-11A8-4E9D-8638-5051013A56AC}` |
| `Boolean` | `boolean` (`bool`) | `{A0CA880C-AFE4-43CB-926C-59AC48496112}` |
| `String` | `string` (`AZStd::string`) | `{03AAAB3F-5C47-5A66-9EBC-D5FA4DB353C9}` |
| `Entity Id` | `EntityId` | `{6383F1D3-BB27-4E6B-A49A-6409B2059EAA}` |

> Nota sobre los nombres de parámetro: Lua los recibe **por posición**, así que el orden de los parámetros y sus **tipos** deben coincidir exactamente con las tablas siguientes. Los nombres se indican exactamente como conviene escribirlos para que coincidan con el código y sean legibles si se usan desde Script Canvas. Solo se permiten tipos primitivos/`EntityId` (ningún parámetro de tipo tabla cruza un ScriptEvent).

### `PlayerEvents` (`PlayerEvents.scriptevents`, 8 métodos)

Address Type: `Entity Id` · Return Type de todos: `None` · Bus ID destino en llamadas: `GameDirectorEntity` (`Entity_[2000000000001]`). Los recibe `GameDirector` mediante `PlayerEvents.Connect(self.playerEventsHandlerTable, self.entityId)`.

| # | Método (Name) | Parámetros en orden (`nombre: Tipo`) | Quién lo envía en el código | Efecto en `GameDirector` |
| --- | --- | --- | --- | --- |
| 1 | `MoveRequest` | `direction: String` | `PlayerController` (`SendPlayerEvent("MoveRequest", direction)`) | `OnMoveRequest` → `TurnSimulator.PlayerMove` con `direction`. |
| 2 | `BasicAttackRequest` | `targetEntity: Entity Id` | `PlayerController:BasicAttack` | `OnBasicAttackRequest`: traduce `targetEntity` a `actorId` y llama a `TurnSimulator.PlayerBasicAttack`. |
| 3 | `AbilityOnActorRequest` | `abilityId: String`, `targetEntity: Entity Id` | `PlayerController:CastAbility` (`targetType` `"self"` o `"target"`) | `OnAbilityOnActorRequest`: lanza habilidad sobre un actor (jugador mismo o NPC objetivo). |
| 4 | `AbilityOnCellRequest` | `abilityId: String`, `col: Number`, `row: Number` | `PlayerController:CastAbility` (`targetType` `"location"`) | `OnAbilityOnCellRequest`: lanza habilidad sobre la celda `(col, row)`. |
| 5 | `SpendAttributeRequest` | `attributeKey: String` | `PlayerController:SpendAttribute(attributeKey)` | `OnSpendAttributeRequest` → `TurnSimulator` / `CharacterStats.SpendAttributePoint` (gratuito; envía `ActorStats` actualizado). |
| 6 | `SpendAbilityRequest` | `abilityId: String` | `PlayerController:SpendAbility(abilityId)` | `OnSpendAbilityRequest` → `TurnSimulator` / `CharacterStats.SpendAbilityPoint` (gratuito; envía `ActorStats` actualizado). |
| 7 | `EndTurnRequest` | *(ninguno — dejar lista de parámetros vacía)* | `PlayerController:EndTurn` | `OnEndTurnRequest` → termina el turno del jugador, ejecuta la fase de NPCs en `TurnSimulator` y devuelve eventos/estado. |
| 8 | `MapEntered` | `mapX: Number`, `mapY: Number`, `col: Number`, `row: Number` | `PlayerController:TryEnterMap` (tras `MapEvents.LoadMap` con éxito) | `MapEntered`: reconstruye simulación en `(mapX, mapY)` conservando la progresión del jugador y respawnea NPCs. |

Valores válidos de los strings:

- `direction`: `"NWest"`, `"North"`, `"NEast"`, `"SWest"`, `"South"`, `"SEast"` (exactamente los mismos nombres que los eventos de teclado `DIRECTION_EVENTS` y las direcciones de `HexMovement`).
- `attributeKey`: `"strength"`, `"dexterity"`, `"intelligence"` o `"constitution"` (en minúsculas).
- `abilityId`: clave de `data/Abilities.lua` perteneciente a la clase (por ejemplo `"fireball"`, `"arcane_shield"`, `"red_ring_of_death"` para `mage`).

### `ActorEvents` (`ActorEvents.scriptevents`, 8 métodos)

Address Type: `Entity Id` · Return Type de todos: `None` · Emisor: `GameDirector` mediante `SendActorEvent(methodName, targetEntity, ...)` que llama a `ActorEvents.Event[methodName](targetEntity, ...)`. Receptores:

- `PlayerEntity` (`Entity_[14996888164760]`): `PlayerController` conecta los 8 métodos en `self.entityId` cuando está en `directorMode`.
- Entidad raíz hija de cada NPC (la que tiene `NpcController`): `NpcController` conecta `ActorEvents` en su `self.entityId` e implementa **los 8 métodos** de la tabla. `BindActor` y `ActorStepped` mueven la vista; `ActorDamaged` es informativo y `ActorDied` detiene el paso; `ActorStats`, `TurnStarted`, `ActionRejected` y `ActorRegistered` son no-ops (hoy solo se envían a `PlayerEntity`, pero si algún día se dirigen a un NPC su handler debe existir). **Importante:** en los handlers Lua de ScriptEvents no basta con no definir un método; si un evento se despacha a una entidad cuyo `handlerTable` no tiene esa clave, O3DE registra `[Error] (ScriptContext) - Internal Error: Callback bound to invalid function (nil)`. Por eso `GameDirector`, `PlayerController` y `NpcController` implementan todos los métodos de sus respectivos buses.

| # | Método (Name) | Parámetros en orden (`nombre: Tipo`) | Nº params | Destino exacto al que lo envía `GameDirector` | Significado |
| --- | --- | --- | --- | --- | --- |
| 1 | `BindActor` | `actorId: Number`, `isPlayer: Boolean`, `col: Number`, `row: Number`, `mapX: Number`, `mapY: Number` | 6 | Jugador → `PlayerEntity`; NPC → `rootEntity` (raíz hija con `NpcController`) | Vincula esa entidad de vista con el `actorId` de la simulación y su celda/mapa inicial. |
| 2 | `ActorStepped` | `actorId: Number`, `col: Number`, `row: Number` | 3 | A `entity` del actor que dio el paso (`PlayerEntity` si es el jugador, `rootEntity` si es NPC) y, **si el que se mueve es un NPC**, además una copia a `PlayerEntity` | Posición lógica nueva de un actor tras un paso. El paso del jugador se envía **una sola vez** a `PlayerEntity`. |
| 3 | `ActorStats` | `actorId: Number`, `hp: Number`, `maxHp: Number`, `energy: Number`, `maxEnergy: Number`, `level: Number`, `xp: Number`, `attributePoints: Number`, `abilityPoints: Number` | **9** | Solo a `PlayerEntity` | Snapshot de recursos y progresión del jugador (`hp`, `maxHp`, `energy`, `maxEnergy`, `level`, `xp` hacia el siguiente nivel, `attributePoints`, `abilityPoints`). |
| 4 | `ActorDamaged` | `actorId: Number`, `amount: Number`, `hpLeft: Number`, `damageType: String` | 4 | A `entity` del actor dañado y, **si el dañado es un NPC**, copia a `PlayerEntity` | `amount` HP perdidos, `hpLeft` HP restantes y `damageType` (`"Physical"`, `"Mental"`, `"Magic"`, ...; `""` si no se especifica). |
| 5 | `ActorDied` | `actorId: Number` | 1 | A `entity` del actor muerto y, **si muere un NPC**, copia a `PlayerEntity` | Marca la muerte del actor (tras enviarlo, `GameDirector` despawnea el ticket del NPC). |
| 6 | `TurnStarted` | `actorId: Number`, `turnNumber: Number`, `isPlayerTurn: Boolean` | 3 | Solo a `PlayerEntity` | Inicio de fase del jugador (`isPlayerTurn = true`, `actorId = playerId` de la simulación, `turnNumber` actual). |
| 7 | `ActionRejected` | `reason: String` | 1 | Solo a `PlayerEntity` | Una petición no se pudo ejecutar (`result.reason` o `"Game over"`). Limpia `awaitingMove` en el cliente. |
| 8 | `ActorRegistered` | `actorId: Number`, `entity: Entity Id`, `isEnemy: Boolean`, `col: Number`, `row: Number` | 5 | Solo a `PlayerEntity` | Registra un NPC vivo en la vista del jugador (`isEnemy = true` en los usos actuales, `entity` = `rootEntity` del NPC). |

> **Nota de implementación sobre destinatarios (verificado en el código actual):**
> - `TurnStarted`, `ActorRegistered`, `ActionRejected` y `ActorStats` se envían **únicamente a `PlayerEntity`** (el `PlayerEntity` configurado en `GameDirector.Properties`). Nunca se envían a la entidad de cada NPC. `TurnStarted` se emite actualmente con `isPlayerTurn = true` al comienzo de la fase del jugador (en `SyncPlayerView` e `HandleResult`, cuando `not state.gameOver and state.phase == "player"`), porque la fase de los NPCs se ejecuta dentro de la llamada síncrona de `TurnSimulator` antes de devolver el control.
> - `BindActor`, `ActorStepped`, `ActorDamaged` y `ActorDied` usan `self.actorIdToEntity[ev.actorId]` como destino principal, que para el jugador ya es `PlayerEntity` y para un NPC es su `rootEntity`; las copias adicionales a `PlayerEntity` solo se hacen para actores que **no** son el jugador (`not isPlayer` / `not char.isPlayer`), evitando mensajes duplicados al jugador.
> - En una acción exitosa del jugador, `HandleResult` emite en este orden: eventos ordenados de simulación (`ActorStepped`, `ActorDamaged`, `ActorDied`, ...) → `ActorStats` → `TurnStarted` (o `ActionRejected("Game over")` si la partida terminó). En una acción rechazada emite solo `ActionRejected`. De este modo `PlayerController` siempre termina limpiando `awaitingMove`.

### Referencias `ScriptEventsAssetRef` ya preasignadas en los `.prefab`

Para que O3DE registre los buses **antes** de la activación de los scripts Lua (`ScriptEventsAssetRef` carga el asset por `AssetBus` y llama a `RegisterInternal`), ya se han escrito en los `.prefab` entradas `ScriptEventsAssetRef` con exactamente el mismo formato JSON que `MapEventsAsset` en `MapSpawner` (`value.$type = "ScriptEventsAssetRef"`, `value.value.Asset.assetId.guid` y `assetHint`, sin `subId` porque el asset principal de `.scriptevents` tiene `SubID = 0`). Los `id` de propiedad usan `crc32(nombre en minúsculas)` (verificado en 27/27 propiedades existentes):

| Archivo `.prefab` | Entidad | Propiedad | Valor |
| --- | --- | --- | --- |
| `Levels/Game/Game.prefab` | `GameDirector` (`Entity_[2000000000001]`) | `PlayerEventsAsset` y `ActorEventsAsset` | GUIDs `{679A0A08-5E8C-54AD-8623-0DBD960261B3}` y `{599E76F7-F03C-5A6E-9FD7-138F82AA8F5E}` con sus `assetHint` |
| `Levels/Game/Game.prefab` | `Player` (`Entity_[14996888164760]`) | `PlayerEventsAsset` y `ActorEventsAsset` | Mismos GUIDs y `assetHint` |
| `Prefabs/npcs/NPC_Spiky.prefab` | Raíz hija `NPC_Spiky` (`Entity_[2100000000001]`, la que tiene `NpcController`) | `ActorEventsAsset` | GUID `{599E76F7-F03C-5A6E-9FD7-138F82AA8F5E}` |
| `Prefabs/npcs/NPC_Mindkicker.prefab` | Raíz hija `NPC_Mindkicker` (`Entity_[2200000000001]`, la que tiene `NpcController`) | `ActorEventsAsset` | GUID `{599E76F7-F03C-5A6E-9FD7-138F82AA8F5E}` |

Si los `.scriptevents` se guardan en `Assets/ScriptEvents/` con esos nombres exactos, **no hace falta tocar el Inspector**: las referencias resolverán automáticamente en cuanto Asset Processor genere los productos. Si se eligieran otras rutas o nombres, habría que reasignar esas cuatro propiedades en el Inspector.

---

## 6. Sincronización inicial, modo director y modo local de respaldo

### Activación y sincronización inicial

- `GameDirector:OnActivate`:
  - Copia propiedades a `self` (`playerEntity`, `playerClassId`, `spikyPrefab`, `mindkickerPrefab`, `spikyCount`, `mindkickerCount`, `minSpawnDistance`, `seed`). Inicializa mapas de tickets/handlers y `mapGeneration = 0`.
  - Comprueba `isValidEntity(self.playerEntity)`. Si falta o no es válido, `WarnOnce` y `return` (`self.active = false`, queda inerte).
  - Comprueba `PlayerEvents ~= nil and PlayerEvents.Connect ~= nil` y `ActorEvents ~= nil and ActorEvents.Event ~= nil`. Si falta alguno de los dos, `WarnOnce` con `Debug.Warning` y `return` inmediato: `GameDirector` queda **inerte** (`self.active == false`, `self.state == nil`, sin NPCs spawneados por él) pero **sin errores Lua**.
  - Conecta `PlayerEvents` en `self.entityId` con los 8 métodos (`self.playerEventsHandler = PlayerEvents.Connect(self.playerEventsHandlerTable, self.entityId)`).
  - Establece `self.active = true`, crea el estado en `(0, 0)` (`CreateSimulationState(0, 0)`), spawnea los NPCs (`SpawnNpcs()`) y sincroniza la vista (`SyncPlayerView()`).
  - Además programa un `TickBus` de un solo uso (`syncTickHandler`): en el **primer `OnTick`** se desconecta a sí mismo y, si `self.active and self.state ~= nil`, vuelve a llamar a `SyncPlayerView()`. Esto cubre el caso de orden de activación en el que `PlayerController` se activa **después** que `GameDirector` (así recibe el `BindActor` propio, `ActorRegistered` de los NPCs ya mapeados, `ActorStats` y `TurnStarted` aunque en la primera pasada aún no estuviera escuchando en `ActorEvents`). Cada NPC recibe su propio `BindActor` en el callback `OnSpawn` de su ticket (`GameDirector:OnNpcSpawn`).
- `SyncPlayerView` emite en orden (solo si `CanHandleRequests()` es verdadero, es decir `self.active == true`, `self.state ~= nil` y `PlayerEntity` válido):
  1. `BindActor` a `PlayerEntity` (`player.id, true, player.col, player.row, mapX, mapY`). Al recibir `BindActor` propio, `PlayerController` fija `self.actorId` y limpia su lista anterior de enemigos para reconstruirla desde `ActorRegistered`.
  2. `ActorRegistered` a `PlayerEntity` por cada NPC vivo que ya tenga `rootEntity` mapeado, iterando `self.state.actorOrder` (`actorId` ascendente en el orden de `actorOrder`).
  3. `ActorStats` a `PlayerEntity` (`SendPlayerStats`).
  4. `TurnStarted` a `PlayerEntity` (`player.id, state.turnNumber, true`) si no es `gameOver` y `phase == "player"`.

### Modos de `PlayerController`

`PlayerController:OnActivate` llama a `ConnectDirectorBus()`:

- **`directorMode = true`** cuando se cumplen **las tres** condiciones:
  1. `Properties.GameDirectorEntity` existe y `:IsValid()` es `true`.
  2. Global `PlayerEvents` existe y tiene `.Event`.
  3. Global `ActorEvents` existe y tiene `.Connect`.
  
  En este modo conecta `ActorEvents` en `self.entityId` (los 8 métodos) y **todas** las acciones (mover, atacar, lanzar habilidad, terminar turno, gastar puntos) se envían por `PlayerEvents` a `gameDirectorEntity` y se confirman por `ActorEvents`. El movimiento del jugador es por turnos: `TryStep` marca `self.awaitingMove = true` antes de `MoveRequest` y solo avanza la animación del paso cuando `GameDirector` confirma con `ActorStepped` propio. `awaitingMove` se limpia al terminar `AdvanceStep`, al recibir `OnActorStepped` propio, `OnActionRejected`, `OnTurnStarted(isPlayerTurn == true)` y `OnActorDied` propio.

- **`directorMode = false` (modo local de respaldo)** si falla cualquiera de las 3 condiciones anteriores:
  - Emite **un único** `Debug.Warning` controlado (`WarnOnce`: `"GameDirectorEntity is missing or invalid..."` o `"PlayerEvents/ActorEvents is not registered; ... (using local movement)"`).
  - No conecta `ActorEvents`.
  - El jugador **puede moverse localmente** por el mapa (`TryStep` valida con `HexMovement.ValidateStep` en su copia local del mapa y anima el paso sin esperar turno) y **puede viajar entre mapas** con `TryEnterMap` (usa `MapEvents.LoadMap`, regenera su mapa local y se coloca en la posición de llegada, sin enviar `MapEntered` a `GameDirector`).
  - Los comandos de combate (`BasicAttack`, `CastAbility`, `EndTurn`, y por tanto las teclas `Attack`, `CastAbility`, `EndTurn`) comprueban `CanSendCombatCommand()` (`directorMode == true and not isDead and not awaitingMove and step == nil and cell ~= nil`) y devuelven `false` sin enviar nada. `SpendAttribute` y `SpendAbility` también devuelven `false`.
  - `SendPlayerEvent` además protege cada llamada: si `directorMode` es falso o `gameDirectorEntity` inválido devuelve `false`; si el método concreto `PlayerEvents.Event[methodName]` no existe (por ejemplo, se creó `PlayerEvents.scriptevents` pero falta una función concreta) emite `WarnOnce` una vez y devuelve `false` sin lanzar excepción.

- **`NpcController` sin `ActorEvents`:** en `OnActivate`, si `ActorEvents == nil or ActorEvents.Connect == nil`, emite `Debug.Warning` una vez (`"NpcController: ActorEvents is not registered; set ActorEventsAsset to bind and move NPCs"`) y no conecta handlers: la entidad queda inerte y sin errores hasta que se creen los buses y se reactive el nivel. En `OnDeactivate` desconecta `tickHandler` (si lo hubiera, deteniendo también la animación de caminata) y `actorEventsHandler`, y limpia sus referencias.

- **`MapEvents` ausente en `TryEnterMap`:** si `MapEvents.Broadcast.LoadMap` no existe o devuelve `~= true` (ningún map spawner cargó el mapa), se registra `Debug.Error` y `TryEnterMap` devuelve `false` **sin** modificar el mapa del jugador y **sin** notificar a `GameDirector`.

---

## 7. Viaje entre mapas (conservando `MapSpawner` y la progresión)

El viaje entre mapas respeta la arquitectura previa: **`MapSpawner` sigue siendo el único responsable de generar y mostrar el mapa físico del nivel**, y `MapEvents.LoadMap` no se duplica ni se reemplaza.

1. `MapSpawner` (`Entity_[355660644415]` en `Game.prefab`) tiene `MapSpawner.lua`, `MapEventsAsset` (`MapEvents.scriptevents`) y el asset de input `GameInput.inputbindings` (que contiene `EnterMap`, además de `LClick`/`RClick`). Este componente y su binding **no se han modificado**.
2. `PlayerController` se conecta a `InputEventNotificationBus` para el evento `"EnterMap"` (los eventos de input en O3DE se notifican por nombre globalmente; aunque el binding físico viva en `GameInput.inputbindings` de `MapSpawner`, el `OnPressed` lo recibe también `PlayerController`).
3. `PlayerController:TryEnterMap()` comprueba que no hay paso en curso (`self.step == nil`), no hay movimiento pendiente de confirmar (`not self.awaitingMove`), el jugador no está muerto (`not self.isDead`), tiene `self.cell` y está sobre una celda con salida (`self.cell.exit ~= nil`).
4. Calcula el mapa destino `(mapX, mapY) = RectMapGenerator.NeighborMap(self.map, exit)` y llama a `MapEvents.Broadcast.LoadMap(mapX, mapY)`.
   - Si no devuelve `true`, aborta con `Debug.Error` y devuelve `false` (no toca posición, no toca simulación).
5. Si `LoadMap` devuelve `true`:
   - `PlayerController` regenera su propia copia lógica del mapa (`RectMapGenerator.Generate(MapConfig, Decorations, mapX, mapY)`), actualiza `mapX`/`mapY`, calcula la celda de llegada opuesta a la salida (`RectMapGenerator.ArrivalPosition(self.map, exit)`) y se coloca con `PlaceOnCell(col, row)`.
   - Solo si `self.directorMode` es `true`, envía `PlayerEvents.Event.MapEntered(gameDirectorEntity, mapX, mapY, self.cell.col, self.cell.row)`. (`GameDirector` **no** conecta `MapEvents`: no hay doble notificación ni carrera entre dos listeners de `LoadMap`.)
6. `GameDirector:MapEntered(mapX, mapY, col, row)` (si `self.active` y `self.mediator` son válidos):
   - Guarda `prevPlayer = self.state.actors[self.state.playerId]` antes de reconstruir nada.
   - Despawnea todos los NPCs del mapa anterior (`DespawnAllTickets()`) y desconecta sus handlers de spawn pendientes.
   - Crea una simulación nueva y determinista para `(mapX, mapY)` (`CreateSimulationState(mapX, mapY, col, row)` → `mapGeneration + 1`, `TurnSimulator.CreateState` con el roster, semilla y distancia mínima de spawn configurados, la casilla de llegada como `playerStart` para que ningún NPC aparezca en ella ni cerca, y re-registro del mapeo del jugador).
   - Resuelve la celda destino `(col, row)` en el mapa nuevo (con fallback a `HexMovement.FindStartCell` si no existiera).
   - Ejecuta `carryOverPlayerProgression(prevPlayer, player)` (ver más abajo) y fija `player.col`/`player.row`, actualizando la posición de mundo de `PlayerEntity` (`TransformBus.Event.SetWorldTranslation`).
   - Spawnea los NPCs del mapa nuevo (`SpawnNpcs()`) y llama a `SyncPlayerView()`, que envía `BindActor`, `ActorRegistered` (de los nuevos NPCs ya vinculados), `ActorStats` (con la progresión conservada) y `TurnStarted`.

### Profundidad del mundo

- El mundo es una pila de capas. La profundidad 1 es la capa del mapa inicial y de sus vecinos por los bordes; una salida interior `down` lleva al mapa de la misma posición en la capa siguiente (profundidad + 1), y su salida `up` devuelve a la misma casilla.
- Las salidas de borde mantienen la profundidad. Cada mapa tiene como mucho una bajada (`MapConfig.DOWN_EXIT_CHANCE`).
- La profundidad va empaquetada en `mapY` (`mapY = filaDeCapa + (profundidad - 1) * WorldLayout.LAYER_STRIDE`), así que los ScriptEvents no cambian. Para leerla: `map.depth`, `WorldLayout.Depth(mapY)` y `WorldLayout.GridY(mapY)`.

Qué conserva exactamente `carryOverPlayerProgression(prevPlayer, newPlayer)` al viajar:

- **Se conserva** (copia profunda independiente, sin compartir referencias entre estados):
  - `newPlayer.sheet = deepCopy(prevPlayer.sheet)`: `level`, `attributePoints`, `abilityPoints`, `levels` (todas las habilidades aprendidas/desbloqueadas y sus niveles).
  - `newPlayer.baseAttributes = deepCopy(prevPlayer.baseAttributes)`: incluye todos los puntos de atributo ya invertidos en `strength`, `dexterity`, `intelligence` o `constitution`.
  - `newPlayer.xp` (progreso de XP hacia el siguiente nivel, `>= 0`).
  - `newPlayer.ammo` (munición restante, `>= 0`).
- **Se recalcula** `CharacterStats.Recalculate(newPlayer)` para obtener `maxHp`, `maxEnergy` y derivados coherentes con los atributos/habilidades conservados, y **se mantienen los valores actuales** de `hp` (`1..maxHp`) y `energy` (`0..maxEnergy`) si el jugador estaba vivo (`prevPlayer.alive ~= false`).
- **Se reinician limpios** en el mapa nuevo: estados temporales de combate (`statuses`, `statusSources`), barreras (`barriers`), habilidades sostenidas activas (`sustained`), acumuladores parciales de regeneración, flags de turno (`engagedByPlayer`) y los NPCs (que se vuelven a sortear/spawnear en el mapa nuevo). La lógica de viaje vive íntegramente en `GameDirector.lua`: los módulos puros (`TurnSimulator`, `CharacterStats`, etc.) no se tocaron.

---

## 8. Controles y API de control para UI

### Hotbar de habilidades

- Construcción en `PlayerController` (`BuildAbilityBar`):
  - Si `AbilityHotbar` no está vacía, la divide por comas, hace `trim` de cada elemento y acepta solo ids no vacíos que existan en `Abilities`. Si tras filtrar queda al menos un id válido, esa es la barra.
  - Si `AbilityHotbar` es `""` (valor por defecto) o no contiene ningún id válido, usa `AbilitySystem.GetClassAbilityIds(classId)` filtrado por `def.kind == "active" or def.kind == "sustained"` (excluye pasivas como `wands`, `light_armor`, `heavy_armor`, etc.).
  - Para `mage` con `AbilityHotbar = ""` la hotbar efectiva es: **`fireball`, `arcane_shield`, `red_ring_of_death`** (en ese orden). `selectedAbilityIndex` empieza en `1` si hay al menos una habilidad y en `0` si la barra está vacía.

### Tabla de controles

`PlayerController` conecta los eventos en `InputEventNotificationBus` en `OnActivate` y los desconecta en `OnDeactivate`. Los 4 eventos nuevos de combate ya están añadidos en `Assets/Input/PlayerInput.inputbindings` (archivo conservado en CRLF con su formato original); los eventos de movimiento, stick, selector e `EnterMap` ya existían.

| Evento de input | Archivo `.inputbindings` (entidad) | Teclado | Mando | Acción en `PlayerController` |
| --- | --- | --- | --- | --- |
| `NWest` | `PlayerInput.inputbindings` (`Player`) | **Q** | — | Mover 1 hex al noroeste (`direction = "NWest"`). Un paso por pulsación (`OnPressed`, no repite al mantener). |
| `North` | `PlayerInput.inputbindings` (`Player`) | **W** | — | Mover 1 hex al norte (`"North"`). |
| `NEast` | `PlayerInput.inputbindings` (`Player`) | **E** | — | Mover 1 hex al noreste (`"NEast"`). |
| `SWest` | `PlayerInput.inputbindings` (`Player`) | **A** | — | Mover 1 hex al suroeste (`"SWest"`). |
| `South` | `PlayerInput.inputbindings` (`Player`) | **S** | — | Mover 1 hex al sur (`"South"`). |
| `SEast` | `PlayerInput.inputbindings` (`Player`) | **D** | — | Mover 1 hex al sureste (`"SEast"`). |
| `JoystickX` / `JoystickY` | `PlayerInput.inputbindings` (`Player`) | — | Stick izquierdo (X / Y) | Movimiento por dirección del stick con dead zone radial (`0.35`), tiempo de estabilización (`0.06 s`) e histéresis angular (`14°`): un paso por empuje en el sector de `HexMovement` correspondiente; vuelve a armarse al volver dentro de la dead zone. |
| `ToggleSelector` | `PlayerInput.inputbindings` (`Player`) | **Tab** | **Select** | `ToggleTargetSelector()`: cicla el enemigo vivo seleccionado. `enemyOrder` se mantiene ordenado ascendentemente por `actorId` y la selección es puramente local (no envía nada por buses). |
| `Attack` | `PlayerInput.inputbindings` (`Player`) | **Espacio** | **R1** | `BasicAttack()` sobre el enemigo seleccionado vivo (`GetSelectedTargetEntity()`). Envía `BasicAttackRequest(targetEntity)`. |
| `CastAbility` | `PlayerInput.inputbindings` (`Player`) | **F** | **X** | `CastAbility()` con la habilidad seleccionada en la hotbar, según su `targetType` en `Abilities` (ver abajo). |
| `NextAbility` | `PlayerInput.inputbindings` (`Player`) | **C** | **B** | `NextAbility()`: avanza circularmente `selectedAbilityIndex` en la hotbar (local). |
| `EndTurn` | `PlayerInput.inputbindings` (`Player`) | **R** | **Y** | `EndTurn()`: envía `EndTurnRequest` al director. |
| `EnterMap` | `GameInput.inputbindings` (`MapSpawner`, ya existente) | **Enter** | **A** | `TryEnterMap()` para viajar al mapa vecino cuando el jugador está sobre una celda con salida. |

Comportamiento de `CastAbility()` según `Abilities[abilityId].targetType`:

- `"self"` → `AbilityOnActorRequest(abilityId, self.entityId)` (sobre el propio jugador, p. ej. `arcane_shield` o `balanced_mind`/`energetic_aura` si son sostenidas/activas sobre uno mismo).
- `"target"` → `AbilityOnActorRequest(abilityId, targetEntity)` donde `targetEntity` es el `EntityId` del enemigo seleccionado vivo (`GetSelectedTargetEntity()`). Si no hay enemigo seleccionado válido, devuelve `false` y no envía nada (p. ej. `fireball`, `bayonet`).
- `"location"` (cualquier otro `targetType` no `"self"`/`"target"` o `"location"` explícito) → `AbilityOnCellRequest(abilityId, col, row)` con `GetSelectedTargetCell()`: usa la celda `(col, row)` del enemigo seleccionado vivo si lo hay; si no, cae al primer vecino walkable válido (`HexMovement.ValidateStep` en orden de direcciones) o, en último caso, la celda actual del jugador.

### Métodos públicos y estado local de la instancia `PlayerController`

Estos métodos existen en `PlayerController` y pueden invocarse desde una UI del propio script o desde consola/herramientas de depuración sobre esa instancia (otros componentes no deben llamarlos directamente por referencia de tabla: la comunicación entre componentes es por buses):

| Método Lua público | Devuelve | Descripción |
| --- | --- | --- |
| `SpendAttribute(attributeKey)` | `boolean` (`true` si envió la petición) | Envía `SpendAttributeRequest(attributeKey)`. **`attributeKey` debe ser minúscula**: `"strength"`, `"dexterity"`, `"intelligence"` o `"constitution"`. Requiere `directorMode` y no estar muerto. **No tiene tecla asignada por defecto** (pensado para botones de UI). |
| `SpendAbility(abilityId)` | `boolean` | Envía `SpendAbilityRequest(abilityId)` para desbloquear (nivel 0→1) o subir de nivel una habilidad de la clase. Requiere `directorMode` y no estar muerto. **Sin tecla por defecto.** |
| `BasicAttack(targetEntity)` | `boolean` | Ataque básico opcionalmente sobre `targetEntity` explícito; si se omite, usa el objetivo seleccionado. |
| `CastAbility()` | `boolean` | Lanza la habilidad seleccionada en la hotbar. |
| `EndTurn()` | `boolean` | Termina el turno. |
| `NextAbility()` / `GetSelectedAbilityId()` | `boolean` / `string o nil` | Avanza el índice de hotbar / devuelve el `abilityId` seleccionado. |
| `ToggleTargetSelector()` / `GetSelectedTargetEntity()` / `GetSelectedTargetActorId()` | `boolean` / `EntityId o nil` / `number o nil` | Cicla objetivo y consulta el seleccionado. |
| `TryEnterMap()` | `boolean` | Intenta cruzar la salida de la celda actual. |

Campos de estado cacheados en la instancia de `PlayerController` (útiles para inspección/depuración local de la propia instancia; para una UI externa separada en otra entidad, la vía limpia según `AGENTS.md` es que esa entidad conecte a `ActorEvents` o se le notifique por bus):

- `actorId` (`number` o `nil`), `isDead` (`boolean`), `directorMode` (`boolean`), `cell` (`table` con `col`, `row`, ...).
- `playerStats`: tabla `{ hp, maxHp, energy, maxEnergy, level, xp, attributePoints, abilityPoints }` actualizada en cada `ActorStats` y sincronizada en `hp` también al recibir `ActorDamaged` propio.
- `lastDamage`: `{ actorId, amount, hpLeft, damageType }` del último daño recibido por `ActorEvents`.
- `turnNumber` (`number`), `isPlayerTurn` (`boolean`), `lastRejectionReason` (`string`, último motivo de `ActionRejected`).
- `abilityBar` (array de `abilityId`), `selectedAbilityIndex` (`number`).
- `enemyOrder` (array ordenado de `actorId` de enemigos vivos), `enemyEntities` (`actorId -> EntityId`), `enemyCells` (`actorId -> { col, row }`), `enemyAlive` (`actorId -> boolean`), `selectedTargetIndex` (`number`).

---

## 9. Pasos manuales pendientes para el humano

Los dos `.scriptevents` y los cuatro prefabs ya existen y están compilados en `Cache/pc`. Quedan solo correcciones en Asset Editor (el agente no puede editar `.scriptevents`) y recargar el nivel.

1. **Corregir `Assets/ScriptEvents/PlayerEvents.scriptevents` y revisar `ActorEvents.scriptevents` en Asset Editor** (nunca editarlos como texto/XML a mano):
   - Abrir **Asset Editor** en el Editor de O3DE (`Tools → Asset Editor` o el icono de Asset Editor).
   - Abrir **`Assets/ScriptEvents/PlayerEvents.scriptevents`**: verificar **Name** = `PlayerEvents`, **Category** = `Script Events`, **Address Type** = **`Entity Id`** y **Return Type = `None`** en todos. El método que actualmente se llama **`mapX`** (sin parámetros) debe renombrarse a **`EndTurnRequest`** (sin parámetros). Sin esta corrección, `PlayerController:EndTurn` detecta que `PlayerEvents.Event.EndTurnRequest` no existe, avisa una vez y el turno no termina. Verificar los otros 7 métodos de la tabla de `PlayerEvents` (sección 5).
   - Abrir **`Assets/ScriptEvents/ActorEvents.scriptevents`**: verificar **Name** = `ActorEvents`, **Category** = `Script Events`, **Address Type** = **`Entity Id`** y los **8 métodos** de la tabla de `ActorEvents` (sección 5) con **Return Type = `None`**. Comprobar especialmente que `ActorStats` tiene **9 parámetros** (`actorId`, `hp`, `maxHp`, `energy`, `maxEnergy`, `level`, `xp`, `attributePoints`, `abilityPoints`, todos `Number`; actualmente el tercero se llama `maxHP`, renombrarlo a `maxHp` es cosmético pero recomendable), que `BindActor` tiene **6** (`isPlayer: Boolean` el segundo) y `ActorRegistered` tiene **5** (`entity: Entity Id`, `isEnemy: Boolean`).
   - Guardar todos los assets (`Ctrl+S` / `File → Save`).
   - *(Nota: el error `Callback bound to invalid function (nil)` no se debe a que falte un `.scriptevents`, sino a que un evento `ActorEvents` (`ActorDamaged`/`ActorDied`) se dirigía a la entidad del NPC y su handler Lua solo tenía `BindActor` y `ActorStepped`. `NpcController` ya implementa los 8 callbacks; si el error reaparece, revisar que el handler de cada entidad conectada a `ActorEvents`/`PlayerEvents` tenga funciones para todos los métodos que recibe.)*
2. **Dejar terminar a Asset Processor** (con el Editor abierto, Asset Processor corre en segundo plano; si está cerrado, abrirlo antes de entrar a Game Mode). Debe:
   - Recompilar `PlayerEvents.scriptevents` y `ActorEvents.scriptevents` (productos en `assets/scriptevents/` con GUIDs `{679A0A08-5E8C-54AD-8623-0DBD960261B3}` y `{599E76F7-F03C-5A6E-9FD7-138F82AA8F5E}`).
   - Compilar los scripts Lua nuevos/modificados a sus `.luac` (`gamedirector.luac`, `playercontroller.luac`, `npccontroller.luac`, `spawnableasset.luac`, etc.).
   - Mantener los productos `.spawnable` ya generados: `Prefabs/npcs/NPC_Spiky.prefab` (`subId` **1330693206**), `Prefabs/npcs/NPC_Mindkicker.prefab` (`subId` **158633928**), `Prefabs/players/Player_Mage.prefab` (`prefabs/players/player_mage.spawnable`) y `Prefabs/players/Player_Soldier.prefab` (`prefabs/players/player_soldier.spawnable`).
3. **Reabrir el nivel en el Editor** (cerrar `Levels/Game/Game.prefab` y volver a abrirlo, o cerrar el nivel y cargarlo de nuevo) y **entrar en Game Mode (`Ctrl+G`)**:
   - Es necesario reactivar el nivel porque los componentes deciden su modo (`directorMode` de `PlayerController`, `active` de `GameDirector`, conexión de `NpcController`) en `OnActivate`. Si el nivel estaba abierto mientras se creaban los `.scriptevents`, ya habían pasado por `OnActivate` en modo de respaldo.
   - Los `ScriptEventsAssetRef` (`PlayerEventsAsset` y `ActorEventsAsset`) **ya están preasignados** en `GameDirector`, `Player` y en la raíz hija de ambos prefabs NPC; no hace falta asignarlos a mano salvo que se les cambie la ruta de carpeta/nombre. Como comprobación visual en Inspector (opcional):
     - `GameDirector` (`Entity_[2000000000001]`): `PlayerEventsAsset` y `ActorEventsAsset` muestran `PlayerEvents` y `ActorEvents`; `PlayerEntity` apunta a `Player`; `SpikyPrefab`/`MindkickerPrefab` son el fallback legacy y `NpcTypes.spiky.prefab`/`NpcTypes.mindkicker.prefab` resuelven los prefabs reales (en runtime aparecen en el log solo si falla la resolución desde `NpcTypes`).
     - `Player` (`Entity_[14996888164760]`): `GameDirectorEntity` apunta a `GameDirector`, `ClassId` = `mage`, `PlayerEventsAsset` y `ActorEventsAsset` asignados; `ModelEntity` apunta al modelo de respaldo. El avatar visible real lo spawnea `PlayerController` desde `Classes.mage.prefab` (`Prefabs/players/Player_Mage.prefab`) y desactiva `ModelEntity`.
     - En `Prefabs/npcs/NPC_Spiky.prefab` y `NPC_Mindkicker.prefab` (Edit Prefab o doble clic): la entidad hija de `ContainerEntity` que tiene `Script` (`NpcController`) muestra `ActorEventsAsset` asignado. La entidad `ContainerEntity` y la entidad `Model` **no** tienen `NpcController`.
     - En `Prefabs/players/Player_Mage.prefab` y `Player_Soldier.prefab`: la raíz hija tiene `Actor` + `AnimGraph` (parámetro `Move`) + material y no tiene scripts; son prefabs solo visuales. Su ruta se edita únicamente en `Classes.lua` (`prefab`).
4. **Prueba rápida en Game Mode**:
   - El jugador aparece en el mapa con el avatar de su clase (`Classes[ClassId].prefab`; por defecto Mage) o con el `ModelEntity` de respaldo si el prefab no está compilado todavía, y hay 4 Spiky y 2 Mindkicker a distancia mínima ≥ 5 de la celda inicial.
   - Mover con Q/W/E/A/S/D o stick izq. gasta un paso de turno y permite a los NPCs reaccionar; al terminar vuelve el control. El parámetro `Move` del `AnimGraph` se escribe en la entidad raíz del prefab visual de la clase.
   - Tab selecciona enemigo, Espacio ataca, F lanza la habilidad de la hotbar (C cambia entre `fireball`, `arcane_shield`, `red_ring_of_death` para `mage`), R termina el turno.
   - Al matar un Spiky (+25 XP) o un Mindkicker (+40 XP), el `actorId` muerto recibe `ActorDied`, desaparece del mundo (ticket completo despawneado) y `ActorStats` refleja `xp` y posibles subidas de nivel (`level`, `attributePoints`, `abilityPoints`).
   - En una celda de salida del mapa, Enter (o A del mando) carga el mapa vecino vía `MapSpawner` y el jugador conserva su nivel, XP acumulada al nivel actual, habilidades aprendidas, puntos sin gastar y atributos invertidos.
   - Para probar otro avatar de clase sin tocar `Game.prefab`, cambiar `PlayerController.ClassId`/`GameDirector.PlayerClassId` a `"soldier"` (o editar `Classes.<clase>.prefab` con la ruta de otro `Prefabs/players/*.prefab` ya compilado).

---

## 10. Verificación automatizada realizada (sin motor)

Se ejecutaron dos suites Lua standalone sobre `lupa` (Lua real interpretado, con buses y `EntityId` simulados solo en el harness de pruebas ubicado fuera del repositorio):

- **Suite pura (`test_player_npc.lua`): 156 checks superados, 0 fallos.**
  - 4 atributos en minúscula y ausencia de razas/`agility`; fórmulas de `maxHp`, `hpRegen`, `maxEnergy`, `energyRegen`, `maxWeight`; topes de evasión (`0.5`) y resistencia mental (`100` con pasivas; `iron_skin` no reduce Mental).
  - Creación de las 5 clases (`classId` correcto) y de NPCs (`classId = nil`, `npcType`, `sheet.levels` exactos `{bayonet=1}` y `{paralize=1, color_explosion=1, project_energy=1}`, niveles 1 y 2, `xpReward` 25 y 40, puntos sin gastar en 0).
  - Campos `prefab` de `Classes` (`soldier`/`mage` con ruta, `monk`/`priest`/`illusionist` vacíos) y de `NpcTypes` (`spiky`/`mindkicker` con ruta); normalización de rutas `.prefab`→`.spawnable` (barras, mayúsculas, prefijos `Cache/pc`/`pc`, espacios, vacíos/no-string); `IsAssetRefValid`; `ResolvePrefab` con catálogo ausente/no encontrado/id inválido/válido y `autoRegister = false`; `ResolveRootEntity` con y sin `TransformBus` (jerarquía, filtrado de entidades inválidas y fallback posicional).
  - XP al matar NPCs, overflow de niveles encadenados y niveles muy superiores a 150 sin overflow numérico; escalado de habilidades sin límite.
  - Determinismo con `sim/Rng.lua` e iteración por `state.actorOrder`.
- **Suite de integración (`test_director_integration.lua`): 235 checks superados, 0 fallos.**
  - Fallback local de `PlayerController` sin buses, activación completa con buses simulados (`PlayerEvents`/`ActorEvents`), enrutado de destinatarios (`BindActor`, `ActorStepped`, `ActorDamaged`, `ActorDied`, `ActorStats` de 9 parámetros, `TurnStarted`, `ActionRejected`, `ActorRegistered`), hotbar CSV y por defecto, `targetType` `"self"`/`"target"`/`"location"`, bajas y ganancia de XP/nivel.
  - Resolución por catálogo de `NpcTypes.*.prefab` y `Classes.*.prefab` (normalización a `prefabs/npcs/npc_*.spawnable` y `prefabs/players/player_*.spawnable`), caché `resolvedNpcPrefabs` de resoluciones exitosas (una consulta por tipo aunque haya varios spawns; los fallos no se cachean pero avisan una sola vez), fallback a `SpikyPrefab`/`MindkickerPrefab` cuando la ruta configurada falta en el catálogo (aviso único) o cuando el campo está vacío (sin aviso ni consulta), fallback de `ResolveNpcRootEntity` sin `TransformBus`, spawn del visual de clase (`mage` y `soldier`), desactivación del `ModelEntity` viejo, reaplicación de `Move=true` si hay paso, despawn del ticket visual en `OnDeactivate` (también si se desactiva antes de `OnSpawn`), fallo de `SpawnAndParentAndTransform`, y conservación de `ModelEntity` con aviso único cuando falla el prefab de clase o está vacío (`monk`).
  - Viaje entre mapas: `TryEnterMap` fallido no notifica a `GameDirector`; `MapEvents.LoadMap` exitoso + `MapEntered` despawnea tickets antiguos, incrementa `mapGeneration`, coloca al jugador en la celda de llegada exacta, respawnea NPCs y **conserva nivel, XP, puntos sin gastar, habilidades aprendidas, atributos invertidos, HP y energía**, enviando `ActorStats` sincronizado.
  - Resiliencia ante métodos concretos ausentes en `PlayerEvents.Event` (avisa una vez sin lanzar error), resolución de `ResolveNpcRootEntity` con `entityList` de 3 entidades (`ContainerEntity` + raíz hija + `Model`, incluso con orden barajado), animación de NPCs y desconexión completa de todos los handlers en `OnDeactivate` de los tres componentes.
  - Prueba extra de `OnActivate`/`OnTick`/`OnDeactivate` con `PlayerEvents = nil` y `ActorEvents = nil`: exactamente los `Debug.Warning` esperados y 0 errores Lua.
- **Assets de datos verificados:**
  - `Levels/Game/Game.prefab` (contiene la entidad `GameDirector`, `Player` con sus nuevas propiedades y las referencias `ScriptEventsAssetRef` preasignadas), los dos `.prefab` NPC y los dos `.prefab` de jugador (`Player_Mage.prefab`, `Player_Soldier.prefab`) son JSON válido (LF, indentación de 4 espacios, sin BOM ni newline final), con `id` de componente únicos y orden de campos canónico, `TransformComponent` con `Parent Entity` coherentes (`ContainerEntity` → raíz hija → `Model` en NPC; `ContainerEntity` → raíz hija en jugador), `materialSlotStableId` `4120846353` en ambos prefabs de jugador, y GUID/`subId`/`assetHint` verificados contra `Cache/assetdb.sqlite` (solo lectura) y las fórmulas deterministas de O3DE. `NPC_Spiky.spawnable`, `NPC_Mindkicker.spawnable`, `player_mage.spawnable` y `player_soldier.spawnable` ya están en el catálogo de `Cache/pc`.
  - `Assets/ScriptEvents/PlayerEvents.scriptevents` y `Assets/ScriptEvents/ActorEvents.scriptevents` existen en el repositorio y sus productos `playerevents.scriptevents` y `actorevents.scriptevents` están en `Cache/pc`. Correcciones detectadas para Asset Editor: `PlayerEvents` tiene `mapX` en lugar de `EndTurnRequest`, y `ActorEvents.ActorStats` nombra el parámetro `maxHP` en lugar de `maxHp`.
  - `Assets/Input/PlayerInput.inputbindings` es XML válido, con los 13 `Event Name` únicos esperados (`NWest`, `North`, `NEast`, `SWest`, `South`, `SEast`, `JoystickX`, `JoystickY`, `ToggleSelector`, `Attack`, `CastAbility`, `NextAbility`, `EndTurn`) y conserva CRLF y su terminación de archivo original. Las teclas nuevas existen en `AzFramework.dll` (`keyboard_key_edit_space`, `keyboard_key_alphanumeric_F`, `keyboard_key_alphanumeric_C`, `keyboard_key_alphanumeric_R`) y los botones de mando (`gamepad_button_r1`, `gamepad_button_x`, `gamepad_button_b`, `gamepad_button_y`).
  - Ningún `.scriptevents`, `.scriptcanvas`, `.py`, `.cpp` o `.h` fue creado o modificado dentro del repositorio durante esta tarea (solo se añadieron/editaron archivos `.lua`, `.prefab` y `.md` permitidos).
