-- ============================================================
-- launch_rocket_Billboard_Follower.lua  （LocalScript）放 StarterPlayerScripts
-- 功能：整块 Teleport 模型（Space Station 门框 + TeleportSign 文字板）绕自身几何中心
--   沿 Y 轴水平旋转，让模型的 +Z（Front）朝向本地玩家角色；只绕 Y，不倾斜。
--   旋转带缓动（指数平滑），靠近定格后离开不会突然甩一下。
-- 冻结条件（任一满足即定格，不再跟随旋转）：
--   1) 角色与模型中心的水平距离 < FREEZE_DISTANCE（十格以内靠近就定）
--   2) 玩家正在登机（登机界面可见）
--   3) 玩家正在飞行（M.flyingState）
-- 依赖：workspace.Teleport；StarterPlayerScripts.launch_rocket_Client_UI（M 总线）
-- ============================================================
local RunService = game:GetService('RunService')
local Players = game:GetService('Players')
local Player = Players.LocalPlayer

local SPS = game.StarterPlayer.StarterPlayerScripts
local UI = require(SPS:WaitForChild('launch_rocket_Client_UI'))

local launchSite = workspace:WaitForChild('LaunchSite', 30)
local teleport = launchSite and launchSite:WaitForChild('Teleport', 30, true)
if not teleport then
	warn('[RocketIncremental] 未找到 workspace.Teleport，整块跟随旋转已跳过')
	return
end

local FREEZE_DISTANCE = 10   -- 角色水平距离小于此值（靠近玩家）定格不旋转
local TURN_RATE = 5          -- 缓动速度（越大越快；5 ≈ 0.4s 转到位）
local YAW_EPS = 0.002        -- 差值小于此值直接对齐，避免永远在微调

-- 绕几何中心（世界 AABB 中心）转：模型无 PrimaryPart 时 GetPivot() 返回 WorldPivot=原点，
-- 直接 PivotTo 会绕原点公转扫弧线。先把 WorldPivot 挪到中心（只改枢轴，不动零件）。
-- StreamingEnabled=true 时启动瞬间零件可能还没复制过来，先等零件数量稳定再取包围盒。
local function partCount()
	local n = 0
	for _, d in ipairs(teleport:GetDescendants()) do
		if d:IsA('BasePart') then n = n + 1 end
	end
	return n
end

do
	local prev = -1
	for _ = 1, 100 do
		local n = partCount()
		if n > 0 and n == prev then break end
		prev = n
		task.wait(0.1)
	end
end

local center
do
	local ok, cf = pcall(function() return (teleport:GetBoundingBox()) end)
	if ok and cf then
		center = cf.Position
	else
		center = teleport:GetPivot().Position
	end
	teleport.WorldPivot = CFrame.new(center)
end

local currentYaw = nil

-- 后到的零件（流式加载 / 运行期新增）单独补一次旋转
teleport.DescendantAdded:Connect(function(d)
	if currentYaw and d:IsA('BasePart') then
		local rot = (CFrame.new(center) * CFrame.Angles(0, currentYaw, 0) * CFrame.new(-center))
		d.CFrame = rot * d.CFrame
	end
end)

-- 角色位置（登机/飞行时角色隐藏，返回 nil 则本帧跳过）
local function charPos()
	local ch = Player.Character
	if not ch then return nil end
	local root = ch:FindFirstChild('HumanoidRootPart') or ch.PrimaryPart
	return root and root.Position
end

-- 冻结判断：靠近 / 登机中 / 飞行中 → true（停止跟随旋转）
local function shouldFreeze(pos)
	local dx = pos.X - center.X
	local dz = pos.Z - center.Z
	if (dx * dx + dz * dz) < FREEZE_DISTANCE * FREEZE_DISTANCE then
		return true
	end
	local bFrame = UI.boarding
	if (bFrame and bFrame.Visible) or UI.flyingState then
		return true
	end
	return false
end

-- 最短弧插值（-π..π 走最近一边）
local function lerpAngle(a, b, t)
	local d = (b - a + math.pi) % (2 * math.pi) - math.pi
	return a + d * t
end

-- 每帧：未被冻结时，整块模型缓动转向角色（+Z 朝角色）
RunService.RenderStepped:Connect(function(dt)
	local pos = charPos()
	if not pos then return end
	if shouldFreeze(pos) then return end
	local dx = pos.X - center.X
	local dz = pos.Z - center.Z
	if (dx * dx + dz * dz) < 1e-4 then return end
	-- CFrame.Angles(0, yaw, 0) 把 +Z 转到 (sin yaw, 0, cos yaw)，所以朝角色 = atan2(dx, dz)
	local targetYaw = math.atan2(dx, dz)
	if not currentYaw then
		currentYaw = targetYaw
		teleport:PivotTo(CFrame.new(center) * CFrame.Angles(0, currentYaw, 0))
		return
	end
	local diff = (targetYaw - currentYaw + math.pi) % (2 * math.pi) - math.pi
	if math.abs(diff) < YAW_EPS then
		if currentYaw ~= targetYaw then
			currentYaw = targetYaw
			teleport:PivotTo(CFrame.new(center) * CFrame.Angles(0, currentYaw, 0))
		end
		return
	end
	local alpha = 1 - math.exp(-TURN_RATE * math.clamp(dt, 0, 0.1))
	currentYaw = lerpAngle(currentYaw, targetYaw, alpha)
	teleport:PivotTo(CFrame.new(center) * CFrame.Angles(0, currentYaw, 0))
end)
