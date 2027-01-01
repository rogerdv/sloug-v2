local FireballController = {
    Properties = {
        CoreEntity = { default = EntityId() },
        TrailEntity = { default = EntityId() },
        ImpactEntity = { default = EntityId() },

        Speed = {
            default = 12.0,
            description = "Velocidad del proyectil (m/s)"
        },

        MaxLifetime = {
            default = 5.0,
            description = "Tiempo maximo de vuelo"
        },

        ImpactDuration = {
            default = 1.2,
            description = "Duracion de la explosion"
        },

        Direction = {
            default = Vector3(0, 1, 0)
        }
    }
}

FireballController.State = {
    FLYING = 1,
    IMPACT = 2,
    FINISHED = 3
}

function FireballController:OnActivate()

    self.state = self.State.FLYING

    self.direction = self.Properties.Direction:GetNormalized()

    self.elapsed = 0
    self.impactElapsed = 0

    self.position =
        TransformBus.Event.GetWorldTranslation(self.entityId)

    self.tickHandler = TickBus.Connect(self)

    self:UpdateVisualPositions()

end

function FireballController:OnTick(deltaTime, timePoint)

    if self.state == self.State.FLYING then

        self:UpdateFlight(deltaTime)

    elseif self.state == self.State.IMPACT then

        self:UpdateImpact(deltaTime)

    end

end

function FireballController:UpdateFlight(dt)

    self.elapsed = self.elapsed + dt

    if self.elapsed >= self.Properties.MaxLifetime then
        self:Detonate(self.position)
        return
    end

    local movement =
        self.direction * self.Properties.Speed * dt

    self.position = self.position + movement

    TransformBus.Event.SetWorldTranslation(
        self.entityId,
        self.position
    )

    self:UpdateVisualPositions()

end

function FireballController:UpdateVisualPositions()

    TransformBus.Event.SetWorldTranslation(
        self.Properties.CoreEntity,
        self.position
    )

    TransformBus.Event.SetWorldTranslation(
        self.Properties.TrailEntity,
        self.position
    )

end

function FireballController:Detonate(hitPosition)

    if self.state ~= self.State.FLYING then
        return
    end

    self.state = self.State.IMPACT

    self.position = hitPosition

    -- Detener los efectos del proyectil
    ParticleRequestBus.Event.Stop(
        self.Properties.CoreEntity
    )

    ParticleRequestBus.Event.Stop(
        self.Properties.TrailEntity
    )

    -- Colocar la explosion
    TransformBus.Event.SetWorldTranslation(
        self.Properties.ImpactEntity,
        hitPosition
    )

    -- Activar la explosion
    ParticleRequestBus.Event.Play(
        self.Properties.ImpactEntity
    )

    self.impactElapsed = 0

end

function FireballController:UpdateImpact(dt)

    self.impactElapsed = self.impactElapsed + dt

    if self.impactElapsed >= self.Properties.ImpactDuration then

        self.state = self.State.FINISHED

        self:OnFinished()

    end

end

function FireballController:OnFinished()

    if self.tickHandler then
        self.tickHandler:Disconnect()
        self.tickHandler = nil
    end

    -- Notificar al sistema que administra los proyectiles.
    -- Este sistema decidirá si destruye la entidad
    -- o la devuelve a un pool.

end

function FireballController:OnCollision(hitPosition, hitEntity)

    if self.state ~= self.State.FLYING then
        return
    end

    -- Evitar impactos repetidos
    self:Detonate(hitPosition)

    -- El sistema de combate puede recibir hitEntity
    -- y aplicar daño o efectos adicionales.

end


function FireballController:OnDeactivate()

    if self.tickHandler then
        self.tickHandler:Disconnect()
        self.tickHandler = nil
    end

end

return FireballController