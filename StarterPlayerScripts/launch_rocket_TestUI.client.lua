-- ============================================================
-- launch_rocket_TestUI （LocalScript，StarterPlayerScripts） 2026-11-13
-- 障碍/罐密度测试面板：速度、障碍密度、罐密度、开始/停止、实时命中率/拾取率。
-- 飞行/障碍/相机全部走原游戏（AUTO 登机 + 正常发射）。
-- ============================================================
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local player = Players.LocalPlayer
local rs = ReplicatedStorage

local deadline = os.clock() + 10
while rs:GetAttribute("TestModeEnabled") == nil and os.clock() < deadline do
	task.wait(0.1)
end
if rs:GetAttribute("TestModeEnabled") ~= true then return end

local function waitEvent(name) return rs:WaitForChild(name, 10) end
local Control = waitEvent("TestControl")
local StatusEvent = waitEvent("TestStatus")
local RoundEvent = waitEvent("TestRound")
local InitEvent = waitEvent("TestInit")
local StopEvent = waitEvent("StopEvent")
if not (Control and StatusEvent and RoundEvent and InitEvent and StopEvent) then
	warn("[TestUI] RemoteEvent 缺失，测试面板不加载")
	return
end

local pg = player:WaitForChild("PlayerGui")
local gui = Instance.new("ScreenGui")
gui.Name = "TestPanelGui"
gui.ResetOnSpawn = false
gui.DisplayOrder = 100
gui.Parent = pg

local panel = Instance.new("Frame")
panel.Size = UDim2.new(0, 420, 0, 438)
panel.Position = UDim2.new(0, 16, 0, 16)
panel.BackgroundColor3 = Color3.fromRGB(18, 18, 24)
panel.BackgroundTransparency = 0.08
panel.BorderSizePixel = 0
panel.Parent = gui
local corner = Instance.new("UICorner"); corner.CornerRadius = UDim.new(0, 8); corner.Parent = panel
local stroke = Instance.new("UIStroke"); stroke.Color = Color3.fromRGB(80, 80, 100); stroke.Thickness = 1; stroke.Parent = panel

local function label(text, pos, size, textSize, color)
	local l = Instance.new("TextLabel")
	l.BackgroundTransparency = 1
	l.Position = pos
	l.Size = size
	l.Text = text
	l.TextColor3 = color or Color3.fromRGB(235, 235, 245)
	l.TextSize = textSize or 13
	l.Font = Enum.Font.Gotham
	l.TextXAlignment = Enum.TextXAlignment.Left
	l.TextYAlignment = Enum.TextYAlignment.Top
	l.Parent = panel
	return l
end

label("障碍 / 燃料罐实测", UDim2.new(0, 12, 0, 8), UDim2.new(1, -24, 0, 24), 18, Color3.fromRGB(120, 200, 255))
label("速度 st/s", UDim2.new(0, 12, 0, 40), UDim2.new(0, 80, 0, 20))
label("障碍 /km", UDim2.new(0, 12, 0, 80), UDim2.new(0, 80, 0, 20))
label("罐 /km", UDim2.new(0, 12, 0, 120), UDim2.new(0, 80, 0, 20))

local speedRow = Instance.new("Frame"); speedRow.BackgroundTransparency = 1; speedRow.Position = UDim2.new(0, 88, 0, 36); speedRow.Size = UDim2.new(1, -100, 0, 28); speedRow.Parent = panel
local densityRow = Instance.new("Frame"); densityRow.BackgroundTransparency = 1; densityRow.Position = UDim2.new(0, 88, 0, 76); densityRow.Size = UDim2.new(1, -100, 0, 28); densityRow.Parent = panel
local tankRow = Instance.new("Frame"); tankRow.BackgroundTransparency = 1; tankRow.Position = UDim2.new(0, 88, 0, 116); tankRow.Size = UDim2.new(1, -100, 0, 28); tankRow.Parent = panel

local function makeButton(parent, text, x, w, h, color)
	local b = Instance.new("TextButton")
	b.Size = UDim2.new(0, w, 0, h)
	b.Position = UDim2.new(0, x, 0, 0)
	b.BackgroundColor3 = color or Color3.fromRGB(48, 48, 60)
	b.BorderSizePixel = 0
	b.Text = text
	b.TextColor3 = Color3.fromRGB(240, 240, 250)
	b.TextSize = 14
	b.Font = Enum.Font.GothamBold
	b.AutoButtonColor = true
	b.Parent = parent
	local c = Instance.new("UICorner"); c.CornerRadius = UDim.new(0, 5); c.Parent = b
	return b
end

local startBtn = makeButton(panel, "开始测试", 12, 112, 32, Color3.fromRGB(40, 120, 70))
startBtn.Position = UDim2.new(0, 12, 0, 156)
local stopBtn = makeButton(panel, "停止", 132, 112, 32, Color3.fromRGB(70, 45, 45))
stopBtn.Position = UDim2.new(0, 132, 0, 156)
local exportBtn = makeButton(panel, "导出", 252, 96, 32, Color3.fromRGB(50, 70, 110))
exportBtn.Position = UDim2.new(0, 252, 0, 156)

local stats = label("", UDim2.new(0, 12, 0, 200), UDim2.new(1, -24, 0, 96), 13)
label("最近结果", UDim2.new(0, 12, 0, 304), UDim2.new(1, -24, 0, 20), 13, Color3.fromRGB(150, 200, 255))
local history = label("", UDim2.new(0, 12, 0, 326), UDim2.new(1, -24, 0, 80), 11, Color3.fromRGB(210, 210, 220))
label("先按右下 AUTO 登机；密度下一轮生效；高度固定 100km", UDim2.new(0, 12, 0, 414), UDim2.new(1, -24, 0, 18), 10, Color3.fromRGB(150, 150, 165))

local speedButtons, densityButtons, tankButtons = {}, {}, {}
local currentSpeed, currentDensity, currentTankDensity, running = nil, nil, nil, false
local historyLines = {}

local function setSelected(buttons, value)
	for _, b in ipairs(buttons) do
		local v = b:GetAttribute("Value")
		b.BackgroundColor3 = (v == value) and Color3.fromRGB(70, 120, 220) or Color3.fromRGB(48, 48, 60)
	end
end

local function buildOptions(speedOptions, densityOptions, tankDensityOptions)
	for _, b in ipairs(speedButtons) do b:Destroy() end
	for _, b in ipairs(densityButtons) do b:Destroy() end
	for _, b in ipairs(tankButtons) do b:Destroy() end
	speedButtons, densityButtons, tankButtons = {}, {}, {}
	local w = math.max(32, math.floor(320 / math.max(1, #speedOptions)) - 4)
	for i, v in ipairs(speedOptions) do
		local b = makeButton(speedRow, tostring(v), (i - 1) * (w + 4), w, 28)
		b:SetAttribute("Value", v)
		b.MouseButton1Click:Connect(function()
			if running then return end
			Control:FireServer({ action = "setSpeed", value = v })
		end)
		speedButtons[#speedButtons + 1] = b
	end
	local w2 = math.max(30, math.floor(320 / math.max(1, #densityOptions)) - 3)
	for i, v in ipairs(densityOptions) do
		local b = makeButton(densityRow, tostring(v), (i - 1) * (w2 + 3), w2, 28)
		b:SetAttribute("Value", v)
		b.MouseButton1Click:Connect(function()
			if running then return end
			Control:FireServer({ action = "setDensity", value = v })
		end)
		densityButtons[#densityButtons + 1] = b
	end
	local w3 = 60
	for i, v in ipairs(tankDensityOptions) do
		local b = makeButton(tankRow, tostring(v), (i - 1) * (w3 + 4), w3, 28)
		b:SetAttribute("Value", v)
		b.MouseButton1Click:Connect(function()
			if running then return end
			Control:FireServer({ action = "setTankDensity", value = v })
		end)
		tankButtons[#tankButtons + 1] = b
	end
end

local function updateStats(data)
	currentSpeed = data.speed
	currentDensity = data.density
	currentTankDensity = data.tankDensity
	running = data.running == true
	setSelected(speedButtons, currentSpeed)
	setSelected(densityButtons, currentDensity)
	setSelected(tankButtons, currentTankDensity)
	startBtn.BackgroundColor3 = running and Color3.fromRGB(35, 55, 45) or Color3.fromRGB(40, 120, 70)
	stopBtn.BackgroundColor3 = running and Color3.fromRGB(150, 60, 60) or Color3.fromRGB(70, 45, 45)
	stats.Text = string.format(
		"速度 %d   障碍 %.1f/km   罐 %.2f/km\n高度 %.0f / %.0f km   实际障碍密度 %.2f/km   seed %d\n撞到 %d   绕过 %d   经过 %d   命中率 %.2f%%\n罐放置 %d   吃到 %d   拾取率 %.1f%%",
		data.speed or 0, data.density or 0, data.tankDensity or 0,
		data.height or 0, data.heightEnd or 0, data.actualDensity or 0, data.seed or 0,
		data.hits or 0, data.passed or 0, data.encounters or 0, data.rate or 0,
		data.tanksPlaced or 0, data.tanksGot or 0, data.pickup or 0)
end

InitEvent.OnClientEvent:Connect(function(data)
	buildOptions(data.speedOptions or { 40, 60, 80, 100, 200, 300, 400 }, data.densityOptions or { 0.5, 1, 2, 3, 4, 5, 6 }, data.tankDensityOptions or { 0.1, 0.2, 0.5, 1.0 })
	currentSpeed = data.speed
	currentDensity = data.density
	currentTankDensity = data.tankDensity
	setSelected(speedButtons, currentSpeed)
	setSelected(densityButtons, currentDensity)
	setSelected(tankButtons, currentTankDensity)
end)
StatusEvent.OnClientEvent:Connect(updateStats)
RoundEvent.OnClientEvent:Connect(function(data)
	local line = string.format("速%d 障%.1f 罐%.2f: %d/%d=%.2f%%  罐%d/%d=%.0f%%",
		data.speed or 0, data.density or 0, data.tankDensity or 0,
		data.hits or 0, data.encounters or 0, data.rate or 0,
		data.tanksGot or 0, data.tanksPlaced or 0, data.pickup or 0)
	table.insert(historyLines, 1, line)
	while #historyLines > 5 do table.remove(historyLines) end
	history.Text = table.concat(historyLines, "\n")
end)

startBtn.MouseButton1Click:Connect(function()
	if running then return end
	Control:FireServer({ action = "start" })
end)
stopBtn.MouseButton1Click:Connect(function()
	if not running then return end
	StopEvent:FireServer("end")
end)
exportBtn.MouseButton1Click:Connect(function()
	Control:FireServer({ action = "dump" })
end)

Control:FireServer({ action = "init" })
