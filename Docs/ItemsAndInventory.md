# Objetos e inventario

El catálogo se encuentra en `Assets/Scripts/data/Items.lua`. Las definiciones únicas se crean por identificador y conservan sus bonificaciones. El botín aleatorio usa las plantillas base. Se desbloquean los niveles low, mid, high y ultra en los niveles de jugador 1, 10, 30 y 60. Al desbloquear cada nivel, el peso relativo de los anteriores se divide entre cuatro.

Las rarezas common, uncommon, rare, exceptional y mythic conceden de cero a cuatro bonificaciones. El equipo modifica atributos, habilidades, protecciones y ataques. La munición y los lanzables pueden añadir tipos de daño. Las pociones pueden restaurar vida o energía adicional.

El jugador puede transportar hasta fuerza efectiva × 20. El equipo sigue dentro de la mochila y cuenta una sola vez. Cada NPC lleva únicamente su arma. El botín de cada baja tiene una probabilidad predeterminada del 35 %. Se recoge automáticamente si cabe. Si supera el límite se emite `lootLost` y se descarta. La secuencia aleatoria de botín se conserva al viajar.

El soldado comienza con 30 balas. Se usa la primera pila compatible. La selección de munición adelanta la pila elegida. Una ráfaga requiere tres proyectiles, incluso si alguno falla. Desequipar o descartar el arma deja al jugador con los puños. Descartar elimina las unidades indicadas del inventario.

## Integración en O3DE

En Asset Editor, añadir estos métodos a los assets existentes con **Address Type = Entity Id** y **Return Type = None**. Los nombres y el orden de los parámetros deben coincidir con los siguientes.

### PlayerEvents en la entidad GameDirector

```text
InventoryRequest(Number revision, String action, Number index, String slot, Number count, Number col, Number row)
```

### ActorEvents en la entidad Player

```text
InventoryReset(Number revision, Number weight, Number limit)
InventoryEntry(Number revision, Number index, String id, String name, String tier, String rarity, Number count, Number weight, Number price, String slot)
```

El director envía el peso total y la capacidad al empezar cada actualización, seguidos de las entradas en orden. Peso y precio de cada entrada son unitarios. La ranura vacía indica que el objeto está guardado. `PlayerController.inventory` contiene la copia de lectura. El director rechaza órdenes de versiones anteriores y vuelve a enviar el inventario.

| Acción | Parámetros utilizados | Turno |
| --- | --- | --- |
| equip | index, slot opcional | Gratis |
| unequip | slot | Gratis |
| ammo | index | Gratis |
| drop | index, count (0 para toda la pila) | Gratis |
| use | index | Según el efecto |
| throw | index, col, row | Según el efecto |

Los índices empiezan en 1. Para parámetros sin uso, enviar 0 o la cadena vacía. La selección automática de anillos usa ring1 y ring2. La llamada Lua dentro del controlador es `InventoryAction(action, index, slot, count, col, row)`. Otras entidades deben enviar el evento dirigido al director. Estos métodos no crean un menú visual.

## Verificación

Desde la raíz del proyecto con Lua 5.4, ejecutar `lua Tests/Items.lua` y `lua Tests/NpcWaves.lua`. En O3DE, guardar los métodos anteriores, esperar al Asset Processor y reabrir el nivel. Verificar que una ráfaga reduce una pila de 30 a 27 y que al cambiar de mapa se mantienen las 27 unidades y las ranuras equipadas.
