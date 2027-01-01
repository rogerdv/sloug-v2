-- Handles game input, like clicks and mouse moved selector
-- Events are defined in GameInput.inputbindings

local GridCoordinates = require("Assets.Scripts.Utils.GridCoordinates")

local GameInput = 
{
    Properties =
    {
        -- Property definitions
    }
}

function GameInput:OnActivate()    
    self.tickHandler = TickBus.Connect(self)
    
    self:ConnectInput()
end

function GameInput:ConnectInput()
	self.inputListeners = {}
    self.inputHandlers = {}
    
    local function connect(eventName, listener)
        table.insert(self.inputListeners, listener)
        table.insert(self.inputHandlers,
            InputEventNotificationBus.Connect(listener, InputEventNotificationId(eventName)))
    end
	
	local controller = self
	
	connect("LClick",{
        --- left click handler
        -- @param listener table: this listener (unused)
        -- @param value number: input value (unused)
        -- @return nil
        OnPressed = function(listener, value)
            controller:LClickHandler()
        end,
    })
    
    connect("RClick",{
        --- left click handler
        -- @param listener table: this listener (unused)
        -- @param value number: input value (unused)
        -- @return nil
        OnPressed = function(listener, value)
            controller:RClickHandler()
        end,
    })
    connect("ControllerX",{
        --- left click handler
        -- @param listener table: this listener (unused)
        -- @param value number: input value (unused)
        -- @return nil
        OnPressed = function(listener, value)
            controller:RClickHandler()
        end,
    })
end

function GameInput:OnTick(dt, time)
end


local function raycastUnderCursor()
    local cursorPos = UiCursorBus.Broadcast.GetUiCursorPosition()
    local cameraId = CameraSystemRequestBus.Broadcast.GetActiveCamera()
    if cursorPos == nil or cameraId == nil or not cameraId:IsValid() then
        return nil
    end
    local startPos = CameraRequestBus.Event.ScreenToWorld(cameraId, cursorPos, 0)
    local endPos = CameraRequestBus.Event.ScreenToWorld(cameraId, cursorPos, 1)
    if startPos == nil or endPos == nil then
        return nil
    end

    local physicsSystem = GetPhysicsSystem()
    if physicsSystem == nil then
        return nil
    end
    local sceneHandle = physicsSystem:GetSceneHandle(DefaultPhysicsSceneName)
    local scene = physicsSystem:GetScene(sceneHandle)
    if scene == nil then
        return nil
    end

    local request = RayCastRequest()
    request.Start = startPos
    request.Direction = (endPos - startPos):GetNormalized()
    request.Distance = 100.0
    request.ReportMultipleHits = true
    local hits = scene:QueryScene(request)
    if hits == nil or hits.HitArray == nil then
        return nil
    end    
    
    local result = {}
    for i = 1, hits.HitArray:Size() do
        local hit = hits.HitArray[i]
        if hit ~= nil and hit.Position ~= nil and hit.EntityId ~= nil then
            local isTile = TagComponentRequestBus.Event.HasTag(hit.EntityId, Crc32("Tile")) == true
            local isNpc = not isTile
                and TagComponentRequestBus.Event.HasTag(hit.EntityId, Crc32("npc")) == true
            if isTile or isNpc then
                local position = hit.Position
                local distance = hit.Distance
                if type(distance) ~= "number" then
                    distance = (position - startPos):GetLength()
                end
                result[#result + 1] = {
                    entityId = hit.EntityId,
                    position = position,
                    distance = distance,
                    isTile = isTile,
                    isNpc = isNpc,
                    order = i,
                }
            end
        end
    end
    -- Orden estable por distancia (el HitArray no garantiza orden).
    table.sort(result, function(a, b)
        if a.distance ~= b.distance then
            return a.distance < b.distance
        end
        return a.order < b.order
    end)
    return result, startPos
end


function GameInput:LClickHandler()
	local hits = raycastUnderCursor()
    if hits == nil or #hits == 0 then
        return
    end
    
    local hit = hits[1]
    local hitPos = hit.position
    if hit.isNpc then
    	Debug.Log("clicked npc") 
    end --isNPC
end

function GameInput:RClickHandler()
	Debug.Log("Right click") 
end


function GameInput:OnDeactivate()
    -- Deactivation Code
    if self.tickHandler ~= nil then
        self.tickHandler:Disconnect()
        self.tickHandler = nil
    end
end


return GameInput