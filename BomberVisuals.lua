
-- Discord: Mavion (@mdanial_rb) | Roblox: danialfarooq
--!strict

--[[
    BOMBER INTERACTION AND VISUAL FEEDBACK CONTROLLER

    This LocalScript manages bomber selection, range visualization,
    hover highlighting, idle animations, and cross-platform input.

    ARCHITECTURE:
    1. Targeting resolves raycast hits into tagged bomber models.
    2. State management maintains one selected bomber and one hovered bomber.
    3. Visual management owns range markers and hover highlights.
    4. Input management translates mouse, touch, and gamepad input.
    5. Lifecycle management releases connections and temporary instances.

    The controller is client-side because all its responsibilities are
    presentation and local interaction. Gameplay-critical placement,
    ownership, and damage validation must remain server-authoritative.
]]

--// Services

local CollectionService = game:GetService("CollectionService")
local Players = game:GetService("Players")
local ReplicatedFirst = game:GetService("ReplicatedFirst")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")
local GuiService = game:GetService("GuiService")

--// Player and asset references

local Player = Players.LocalPlayer

local Modules = ReplicatedStorage:WaitForChild("Module")
local Libraries = Modules:WaitForChild("Libraries")

local bomberData = require(Libraries:WaitForChild("Bombers"))

local Assets = ReplicatedFirst:WaitForChild("Assets")
local RangeMarkerTemplate = Assets:WaitForChild("RangeMarker")
local Animations = Assets:WaitForChild("Animations")

--// Type definitions

type BomberData = {
    Range: number,
}

type RangeAnimation = {
    Marker: BasePart,
    TargetSize: Vector3,
    OvershootSize: Vector3,
    ReachedOvershoot: boolean,
    Decal: Decal?,
}

type BomberRegistry = {
    Connections: {[string]: RBXScriptConnection},
    RangeMarker: BasePart?,
    Highlight: Highlight?,
    HighlightTween: Tween?,
    IdleTrack: AnimationTrack?,
}

--// Configuration

local MAX_RAY_DISTANCE = 1000
local GAMEPAD_UPDATE_RATE = 1 / 30

local RANGE_ANIMATION_SPEED = 18
local RANGE_ROTATION_SPEED = 6

local RANGE_OVERSHOOT_MULTIPLIER = 1.08
local RANGE_OVERSHOOT_THRESHOLD = 0.1
local RANGE_SETTLE_THRESHOLD = 0.05

local HIGHLIGHT_IN_TIME = 0.12
local HIGHLIGHT_OUT_TIME = 0.1

local HIGHLIGHT_IN_INFO = TweenInfo.new(
    HIGHLIGHT_IN_TIME,
    Enum.EasingStyle.Quad,
    Enum.EasingDirection.Out
)

local HIGHLIGHT_OUT_INFO = TweenInfo.new(
    HIGHLIGHT_OUT_TIME,
    Enum.EasingStyle.Quad,
    Enum.EasingDirection.In
)

--// Runtime state

local ActiveRangeBomber: Model? = nil
local HoveredBomber: Model? = nil

local UsingGamepad = false
local GamepadAccumulator = 0

--// Object registries

-- Each model receives one registry entry. Keeping its resources together
-- makes lifecycle cleanup predictable and prevents parallel lookup tables
-- from becoming inconsistent when a model is removed.
local Registries: {[Model]: BomberRegistry} = {}

-- Range animations share one RenderStepped connection instead of creating
-- an independent frame connection for every visible bomber.
local ActiveRangeAnimations: {[Model]: RangeAnimation} = {}

--// Raycast configuration

local RayParams = RaycastParams.new()

RayParams.FilterType = Enum.RaycastFilterType.Exclude
RayParams.IgnoreWater = true

-- The local character must be excluded because its body parts can otherwise
-- intercept selection rays before they reach the intended bomber.
local function updateRaycastFilter(): ()
    local Character = Player.Character

    RayParams.FilterDescendantsInstances = if Character
        then {Character}
        else {}
end

updateRaycastFilter()

Player.CharacterAdded:Connect(updateRaycastFilter)

--// Target resolution

local function isTargetModel(model: Model?): boolean
    if not model then
        return false
    end

    return CollectionService:HasTag(model, "Bombers")
        or CollectionService:HasTag(model, "Placing")
end

-- A raycast returns the exact BasePart it intersects, not necessarily the
-- model that owns it. Walking upward allows nested visual models and
-- individual body parts to resolve to their tagged gameplay model.
local function getTargetModel(instance: Instance?): Model?
    local current = instance

    while current do
        if current:IsA("Model") and isTargetModel(current) then
            return current
        end

        current = current.Parent
    end

    return nil
end

--// Registry management

local function getRegistry(model: Model): BomberRegistry?
    return Registries[model]
end

local function registerBomber(model: Model): BomberRegistry
    local existing = Registries[model]

    if existing then
        return existing
    end

    local registry: BomberRegistry = {
        Connections = {},
        RangeMarker = nil,
        Highlight = nil,
        HighlightTween = nil,
        IdleTrack = nil,
    }

    Registries[model] = registry

    return registry
end

--// Range visualization

local function stopRangeAnimation(model: Model): ()
    ActiveRangeAnimations[model] = nil
end

local function removeVisual(model: Model): ()
    local registry = getRegistry(model)

    stopRangeAnimation(model)

    if not registry then
        return
    end

    local marker = registry.RangeMarker

    if not marker then
        return
    end

    registry.RangeMarker = nil
    marker:Destroy()
end

local function createVisual(model: Model): ()
    local primaryPart = model.PrimaryPart

    if not primaryPart then
        warn(model.Name .. " has no PrimaryPart")
        return
    end

    -- The data module is the single source of truth for bomber range.
    -- Keeping range configuration outside this controller prevents visual
    -- calculations from duplicating individual bomber balance values.
    local data = bomberData[model.Name] :: BomberData?

    if not data or typeof(data.Range) ~= "number" then
        warn(model.Name .. " has missing or invalid range data")
        return
    end

    local registry = registerBomber(model)
    local marker = registry.RangeMarker

    if not marker then
        if not RangeMarkerTemplate:IsA("BasePart") then
            warn("RangeMarker must be a BasePart")
            return
        end

        marker = RangeMarkerTemplate:Clone() :: BasePart

        -- The marker is parented to the primary part so it follows the
        -- bomber automatically without requiring a separate position update.
        local baseCFrame =
            CFrame.new(
                primaryPart.Position
                - Vector3.new(0, primaryPart.Size.Y / 2, 0)
            )
            * CFrame.fromEulerAnglesXYZ(
                0,
                math.rad(90),
                math.rad(90)
            )

        marker.Size = Vector3.new(0.1, 0, 0)
        marker.Parent = primaryPart
        marker:PivotTo(baseCFrame)

        registry.RangeMarker = marker
    end

    stopRangeAnimation(model)

    local targetSize = Vector3.new(
        0.1,
        data.Range,
        data.Range
    )

    -- A small overshoot creates a more readable appearance when a bomber
    -- is selected. The animation settles at the actual configured range.
    local overshootSize = Vector3.new(
        0.1,
        data.Range * RANGE_OVERSHOOT_MULTIPLIER,
        data.Range * RANGE_OVERSHOOT_MULTIPLIER
    )

    local decalInstance = marker:FindFirstChild("Decal")
    local decal = if decalInstance and decalInstance:IsA("Decal")
        then decalInstance
        else nil

    ActiveRangeAnimations[model] = {
        Marker = marker,
        TargetSize = targetSize,
        OvershootSize = overshootSize,
        ReachedOvershoot = false,
        Decal = decal,
    }
end

--// Highlight management

local function stopHighlightTween(model: Model): ()
    local registry = getRegistry(model)

    if not registry then
        return
    end

    local tween = registry.HighlightTween

    if not tween then
        return
    end

    registry.HighlightTween = nil
    tween:Cancel()
end

local function destroyHighlight(model: Model): ()
    local registry = getRegistry(model)

    if not registry then
        return
    end

    stopHighlightTween(model)

    local highlight = registry.Highlight

    if not highlight then
        return
    end

    registry.Highlight = nil
    highlight:Destroy()
end

local function createHighlight(model: Model): ()
    local registry = registerBomber(model)
    local highlight = registry.Highlight

    if not highlight then
        highlight = Instance.new("Highlight")

        highlight.Name = "HoverHighlight"
        highlight.Adornee = model
        highlight.DepthMode = Enum.HighlightDepthMode.Occluded

        highlight.FillTransparency = 1
        highlight.OutlineTransparency = 1

        highlight.Parent = model

        registry.Highlight = highlight
    end

    stopHighlightTween(model)

    local tween = TweenService:Create(
        highlight,
        HIGHLIGHT_IN_INFO,
        {
            FillTransparency = 1,
            OutlineTransparency = 0,
        }
    )

    registry.HighlightTween = tween

    -- Completion callbacks can run after another input event has started
    -- a replacement tween. Identity checking prevents an older callback
    -- from clearing the newer animation's registry entry.
    tween.Completed:Connect(function()
        if registry.HighlightTween ~= tween then
            return
        end

        registry.HighlightTween = nil
    end)

    tween:Play()
end

local function removeHighlight(model: Model): ()
    local registry = getRegistry(model)

    if not registry then
        return
    end

    local highlight = registry.Highlight

    if not highlight then
        return
    end

    stopHighlightTween(model)

    local tween = TweenService:Create(
        highlight,
        HIGHLIGHT_OUT_INFO,
        {
            FillTransparency = 1,
            OutlineTransparency = 1,
        }
    )

    registry.HighlightTween = tween

    tween.Completed:Connect(function()
        if registry.HighlightTween ~= tween then
            return
        end

        if registry.Highlight ~= highlight then
            return
        end

        registry.HighlightTween = nil
        registry.Highlight = nil

        highlight:Destroy()
    end)

    tween:Play()
end

--// Selection state

local function setHoveredBomber(model: Model?): ()
    if HoveredBomber == model then
        return
    end

    local previous = HoveredBomber

    HoveredBomber = model

    -- Update the state before playing effects so subsequent input events
    -- immediately observe the new target rather than the previous one.
    if previous then
        removeHighlight(previous)
    end

    if model and model.Parent then
        createHighlight(model)
    end
end

local function clearRange(): ()
    local previous = ActiveRangeBomber

    ActiveRangeBomber = nil

    if not previous or not previous.Parent then
        return
    end

    previous:SetAttribute("RangeHighlight", false)
end

local function setRange(model: Model?): ()
    if not model then
        clearRange()
        return
    end

    if not model.Parent or not isTargetModel(model) then
        return
    end

    if model:GetAttribute("Placing") then
        return
    end

    if ActiveRangeBomber == model then
        clearRange()
        return
    end

    local previous = ActiveRangeBomber

    ActiveRangeBomber = model

    -- Only one range can be selected at a time. The attribute is used as
    -- the shared state signal so the visual controller also responds to
    -- changes made by other existing gameplay systems.
    if previous and previous.Parent then
        previous:SetAttribute("RangeHighlight", false)
    end

    model:SetAttribute("RangeHighlight", true)
end

--// Animation management

local function playIdleAnimation(model: Model): ()
    if model:GetAttribute("Placing") then
        return
    end

    local visual = model:FindFirstChild("Visual")

    if not visual then
        return
    end

    local humanoid = visual:FindFirstChildOfClass("Humanoid")

    if not humanoid then
        return
    end

    local animation = Animations:FindFirstChild(model.Name .. "Idle")

    if not animation or not animation:IsA("Animation") then
        return
    end

    local registry = registerBomber(model)

    if registry.IdleTrack then
        return
    end

    local animator = humanoid:FindFirstChildOfClass("Animator")

    if not animator then
        animator = Instance.new("Animator")
        animator.Parent = humanoid
    end

    local track = animator:LoadAnimation(animation)

    registry.IdleTrack = track
    track:Play()
end

local function stopIdleAnimation(model: Model): ()
    local registry = getRegistry(model)

    if not registry then
        return
    end

    local track = registry.IdleTrack

    if not track then
        return
    end

    registry.IdleTrack = nil
    track:Stop()
    track:Destroy()
end

--// Lifecycle management

local function cleanupBomber(model: Model, destroying: boolean?): ()
    local registry = getRegistry(model)

    if not registry then
        return
    end

    -- Clear global references before destroying their resources. This
    -- prevents future input events from interacting with a removed model.
    if HoveredBomber == model then
        HoveredBomber = nil
    end

    if ActiveRangeBomber == model then
        ActiveRangeBomber = nil
    end

    stopRangeAnimation(model)
    removeVisual(model)

    if destroying then
        destroyHighlight(model)
    else
        removeHighlight(model)
    end

    stopIdleAnimation(model)

    -- Connections are disconnected from a single registry so adding a
    -- future listener does not require another independent cleanup table.
    for name, connection in registry.Connections do
        connection:Disconnect()
        registry.Connections[name] = nil
    end

    Registries[model] = nil
end

--// Bomber initialization

local function updateVisual(instance: Instance): ()
    if not instance:IsA("Model") then
        return
    end

    if not isTargetModel(instance) then
        return
    end

    local model = instance
    local registry = registerBomber(model)

    if registry.Connections.RangeChanged then
        return
    end

    -- If multiple models already contain a selected attribute, the first
    -- initialized model retains selection. This maintains the controller's
    -- single-selection invariant without creating multiple range markers.
    if model:GetAttribute("RangeHighlight") then
        if not ActiveRangeBomber then
            ActiveRangeBomber = model
        else
            model:SetAttribute("RangeHighlight", false)
        end
    end

    if model:GetAttribute("RangeHighlight") then
        createVisual(model)
    end

    playIdleAnimation(model)

    -- AttributeChanged is the bridge between selection state and visual
    -- state. This allows external systems to update the range without
    -- directly calling this LocalScript's internal functions.
    registry.Connections.RangeChanged =
        model:GetAttributeChangedSignal("RangeHighlight"):Connect(function()
            if not model.Parent then
                return
            end

            if model:GetAttribute("RangeHighlight") then
                if ActiveRangeBomber ~= model then
                    local previous = ActiveRangeBomber

                    ActiveRangeBomber = model

                    if previous and previous.Parent then
                        previous:SetAttribute("RangeHighlight", false)
                    end
                end

                createVisual(model)
                return
            end

            if ActiveRangeBomber == model then
                ActiveRangeBomber = nil
            end

            removeVisual(model)
        end)

    -- Placing is a separate state from range selection. Listening for it
    -- prevents temporary placement models from retaining idle animations
    -- or being accidentally selected through a previously cached target.
    registry.Connections.PlacingChanged =
        model:GetAttributeChangedSignal("Placing"):Connect(function()
            if model:GetAttribute("Placing") then
                if ActiveRangeBomber == model then
                    clearRange()
                end

                if HoveredBomber == model then
                    setHoveredBomber(nil)
                end

                stopIdleAnimation(model)
                return
            end

            playIdleAnimation(model)
        end)

    -- Destroying is handled separately from tag removal because destruction
    -- requires immediate visual cleanup rather than a fade-out animation.
    registry.Connections.Destroying = model.Destroying:Connect(function()
        cleanupBomber(model, true)
    end)
end

--// Tag lifecycle

local function onBomberAdded(instance: Instance): ()
    updateVisual(instance)
end

local function onBomberRemoved(instance: Instance): ()
    if not instance:IsA("Model") then
        return
    end

    -- A model can have both tags. Removing one must not unregister it while
    -- the other still identifies it as a valid interaction target.
    if isTargetModel(instance) then
        return
    end

    cleanupBomber(instance, false)
end

--// Coordinate conversion and targeting

local function getViewportPosition(screenPosition: Vector2): Vector2
    local topLeftInset = GuiService:GetGuiInset()

    -- GetMouseLocation and touch screen positions use screen coordinates,
    -- while ViewportPointToRay expects viewport coordinates. Subtracting
    -- the top-left inset keeps selection aligned beneath CoreGui.
    return screenPosition - topLeftInset
end

local function raycastAtViewportPosition(position: Vector2): Model?
    local camera = workspace.CurrentCamera

    if not camera then
        return nil
    end

    local ray = camera:ViewportPointToRay(position.X, position.Y)

    local result = workspace:Raycast(
        ray.Origin,
        ray.Direction * MAX_RAY_DISTANCE,
        RayParams
    )

    if not result then
        return nil
    end

    return getTargetModel(result.Instance)
end

local function raycastAtScreenPosition(screenPosition: Vector2): Model?
    return raycastAtViewportPosition(
        getViewportPosition(screenPosition)
    )
end

local function getCenterScreenPosition(): Vector2
    local camera = workspace.CurrentCamera

    if not camera then
        return Vector2.zero
    end

    -- Gamepad targeting is camera-centered, so viewport coordinates are
    -- used directly instead of applying the screen GUI inset correction.
    local viewportSize = camera.ViewportSize

    return viewportSize * 0.5
end

--// Input classification

local function isGamepad(inputType: Enum.UserInputType): boolean
    return inputType == Enum.UserInputType.Gamepad1
        or inputType == Enum.UserInputType.Gamepad2
        or inputType == Enum.UserInputType.Gamepad3
        or inputType == Enum.UserInputType.Gamepad4
        or inputType == Enum.UserInputType.Gamepad5
        or inputType == Enum.UserInputType.Gamepad6
        or inputType == Enum.UserInputType.Gamepad7
        or inputType == Enum.UserInputType.Gamepad8
end

local function getSelectableModel(model: Model?): Model?
    if not model then
        return nil
    end

    if not model.Parent or not isTargetModel(model) then
        return nil
    end

    if model:GetAttribute("Placing") then
        return nil
    end

    return model
end

local function updateHoverAtPosition(position: Vector2): ()
    local model = raycastAtViewportPosition(position)

    setHoveredBomber(getSelectableModel(model))
end

local function selectAtPosition(position: Vector2): ()
    local model = raycastAtViewportPosition(position)

    setRange(getSelectableModel(model))
end

--// Device switching

UserInputService.LastInputTypeChanged:Connect(function(inputType)
    UsingGamepad = isGamepad(inputType)

    if UsingGamepad then
        return
    end

    -- Touch devices have no persistent pointer location. Removing the
    -- previous hover state avoids leaving a mouse highlight visible when
    -- the player transitions to mobile interaction.
    if inputType == Enum.UserInputType.Touch then
        setHoveredBomber(nil)
    end
end)

--// Mouse movement

UserInputService.InputChanged:Connect(function(input, gameProcessed)
    if gameProcessed or UsingGamepad then
        return
    end

    if input.UserInputType ~= Enum.UserInputType.MouseMovement then
        return
    end

    local mousePosition = UserInputService:GetMouseLocation()

    updateHoverAtPosition(
        getViewportPosition(mousePosition)
    )
end)

--// Mouse and gamepad selection

UserInputService.InputBegan:Connect(function(input, gameProcessed)
    if gameProcessed then
        return
    end

    if input.UserInputType == Enum.UserInputType.MouseButton1 then
        local mousePosition = UserInputService:GetMouseLocation()

        selectAtPosition(
            getViewportPosition(mousePosition)
        )

        return
    end

    if input.KeyCode == Enum.KeyCode.ButtonA then
        selectAtPosition(getCenterScreenPosition())
    end
end)

--// Mobile selection

UserInputService.TouchTap:Connect(function(touchPositions, gameProcessed)
    if gameProcessed then
        return
    end

    local screenPosition = touchPositions[1]

    if not screenPosition then
        return
    end

    selectAtPosition(
        getViewportPosition(screenPosition)
    )
end)

--// Centralized frame update

-- Range animation and gamepad hover checks share one frame callback.
-- This avoids creating a separate RenderStepped connection for every
-- selected range and keeps frame-dependent work in one predictable place.
RunService.RenderStepped:Connect(function(dt)
    for model, animation in ActiveRangeAnimations do
        local marker = animation.Marker

        if not model.Parent or not marker.Parent then
            stopRangeAnimation(model)

            if model.Parent then
                removeVisual(model)
            end

            continue
        end

        -- Exponential-style interpolation is approximated using a clamped
        -- delta-time factor. It produces smooth visual motion without
        -- creating or managing a Tween object for every range marker.
        local goal = if animation.ReachedOvershoot
            then animation.TargetSize
            else animation.OvershootSize

        marker.Size = marker.Size:Lerp(
            goal,
            math.clamp(dt * RANGE_ANIMATION_SPEED, 0, 1)
        )

        if animation.Decal then
            animation.Decal.Rotation =
                (animation.Decal.Rotation + RANGE_ROTATION_SPEED * dt) % 360
        end

        if not animation.ReachedOvershoot then
            if (marker.Size - animation.OvershootSize).Magnitude
                < RANGE_OVERSHOOT_THRESHOLD then

                animation.ReachedOvershoot = true
            end

            continue
        end

        if (marker.Size - animation.TargetSize).Magnitude
            < RANGE_SETTLE_THRESHOLD then

            marker.Size = animation.TargetSize
            stopRangeAnimation(model)
        end
    end

    -- Gamepad targeting does not depend on mouse movement events.
    -- Throttling its raycast frequency reduces unnecessary spatial queries
    -- while preserving responsive camera-centered selection.
    if not UsingGamepad then
        return
    end

    GamepadAccumulator += dt

    if GamepadAccumulator < GAMEPAD_UPDATE_RATE then
        return
    end

    GamepadAccumulator %= GAMEPAD_UPDATE_RATE

    updateHoverAtPosition(getCenterScreenPosition())
end)

--// Existing bomber initialization

-- Existing tagged models must be initialized before listening for new ones.
-- This ordering ensures already-loaded gameplay objects receive the same
-- connections and visual setup as models created later.
for _, bomber in CollectionService:GetTagged("Bombers") do
    updateVisual(bomber)
end

for _, bomber in CollectionService:GetTagged("Placing") do
    updateVisual(bomber)
end

--// Future bomber registration

-- Both tags use the same initializer because their interaction lifecycle
-- and visual resources are shared. The registry prevents duplicate setup
-- when a model receives both tags.
CollectionService:GetInstanceAddedSignal("Bombers"):Connect(onBomberAdded)
CollectionService:GetInstanceAddedSignal("Placing"):Connect(onBomberAdded)

--// Future bomber removal

-- Tag removal is observed independently from instance destruction. This
-- prevents stale registry entries when gameplay systems remove tags but
-- retain the actual model in Workspace.
CollectionService:GetInstanceRemovedSignal("Bombers"):Connect(onBomberRemoved)
CollectionService:GetInstanceRemovedSignal("Placing"):Connect(onBomberRemoved)
