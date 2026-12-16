-- Draws a ball for every other player and lets yours follow your character.
-- Press G to wave.
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local net = game:GetService("ReplicatedStorage"):WaitForChild("Net")
local Rules = require(net:WaitForChild("Rules"))
local view = require(script:WaitForChild("PlayerView"))(require(net), Rules)

local COLORS = { none = Color3.new(1, 1, 1), wave = Color3.new(1, 0.8, 0), sit = Color3.new(0, 0.6, 1) }
local balls: { [number]: Part } = {}

local function draw(id: number, position: Vector3, emote: string)
	local ball = balls[id]
	if ball == nil then
		ball = Instance.new("Part")
		ball.Name = `Player{id}`
		ball.Shape = Enum.PartType.Ball
		ball.Size = Vector3.one * 2
		ball.Material = Enum.Material.Neon
		ball.Anchored = true
		ball.CanCollide = false
		ball.Parent = workspace
		balls[id] = ball
	end
	ball.Position = position
	ball.Color = COLORS[emote]
end

local joined, reason = view.join()
while not joined do
	warn(`Could not join ({reason}); trying again`)
	task.wait(2)
	joined, reason = view.join()
end
print(`Joined as {view.id}`)

RunService.PreSimulation:Connect(function(dt)
	local character = Players.LocalPlayer.Character
	local root = character and character:FindFirstChild("HumanoidRootPart")
	if root then
		view.step(dt, root.Position + Vector3.new(0, 5, 0))
	end
	draw(view.id, view.position, "none")
	for id, other in view.others do
		draw(id, other.position, other.emote)
	end
	for id, ball in balls do
		if id ~= view.id and view.others[id] == nil then
			ball:Destroy()
			balls[id] = nil
		end
	end
end)

UserInputService.InputBegan:Connect(function(input, processed)
	if not processed and input.KeyCode == Enum.KeyCode.G then
		print("Wave:", view.setEmote("wave"))
	end
end)
