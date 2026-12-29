-- CAmera controller
-- @author: rogerdv

local FollowCamera = 
{
    Properties =
    {
        Player = {
            default = EntityId(),
            description = "Entidad que sigue la camara (normalmente el jugador)",
        },
    }
}

function FollowCamera:OnActivate()
    -- Copia de la propiedad: no se escribe en self.Properties en runtime.
    self.target = self.Properties.Player
    if self.target == nil or not self.target:IsValid() then
        Debug.Warning(false, "FollowCamera: la propiedad Player no tiene entidad asignada; la camara no se movera")
        self.target = nil
        return
    end
    self.TickBusHandler = TickBus.Connect(self)
end

function FollowCamera:OnTick(dt, time)
	--Delta=dt
	
	local TPos = TransformBus.Event.GetWorldTranslation(self.target)
	if TPos~=nil then
		TransformBus.Event.SetWorldTranslation(self.entityId, TPos)
	end
	
	
end

function FollowCamera:OnDeactivate()
    -- Deactivation Code
    if self.TickBusHandler ~= nil then
        self.TickBusHandler:Disconnect()
        self.TickBusHandler = nil
    end
    -- [REVISION O3DE] Otras mejoras: suavizar con un Lerp (Vector3) usando dt y un offset configurable, y
    -- valorar el componente CameraRig/Follow de CameraFramework (ya activo
    -- en project.json) en lugar de un script propio.
end

return FollowCamera