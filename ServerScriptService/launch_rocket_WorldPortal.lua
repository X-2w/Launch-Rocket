local DEBUG_PORTAL = false
local _rawPrint, _rawWarn = print, warn
local function pprint(...) if DEBUG_PORTAL then _rawPrint(...) end end
local function pwarn(...) if DEBUG_PORTAL then _rawWarn(...) end end
-- ============================================================
-- launch_rocket_WorldPortal.lua  (ModuleScript)
-- 世界传送：
--   ① 监听 workspace.Teleport 里现成的按钮（ProximityPrompt 名 = "Space Station"）
--   ② 在 Teleport 模型上摆一块**实体文字板**（Part + SurfaceGui，随距离自然缩放）
--   ③ 飞行高度到达本世界上限时自动传送
-- 目标场景名由 Config.worlds[当前世界].nextWorldScene 指定
-- ============================================================
local M = require(script.Parent.launch_rocket_Server_Data)
local TeleportService = game:GetService("TeleportService")
local RunService = game:GetService("RunService")
local Config = require(script.Parent.launch_rocket_Config)

local PROMPT_NAME = Config.portalPromptName or "Space Station"
local BOARD_NAME = "TeleportSign"

local function currentTargetScene()
	return Config.nextWorldScene or PROMPT_NAME
end

-- 找场景根：优先 workspace 顶层，其次 Teleport 模型内
local function findScene(name)
	if not name then return nil end
	local direct = workspace:FindFirstChild(name)
	if direct and not direct:IsA("ProximityPrompt") then return direct end
	local tp = workspace:FindFirstChild("Teleport", true)
	if tp then
		local inner = tp:FindFirstChild(name, true)
		if inner and not inner:IsA("ProximityPrompt") then return inner end
	end
	local low = string.lower(name)
	for _, c in ipairs(workspace:GetChildren()) do
		if string.lower(c.Name) == low and not c:IsA("ProximityPrompt") then return c end
	end
	return nil
end

local function findSpawn(scene)
	for _, key in ipairs({ "Respawn_1", "Spawn", "SpawnLocation", "Respawn" }) do
		local c = scene:FindFirstChild(key, true)
		if c and c:IsA("BasePart") then
			return c.Position + Vector3.new(0, 4, 0)
		end
	end
	if scene:IsA("Model") then
		local ok, cf, size = pcall(function() return scene:GetBoundingBox() end)
		if ok and cf and size then
			return cf.Position + Vector3.new(0, size.Y * 0.5 + 8, 0)
		end
	end
	-- Folder：退而求其次用所有零件的中心
	local minV, maxV
	for _, d in ipairs(scene:GetDescendants()) do
		if d:IsA("BasePart") then
			local p = d.Position
			if not minV then minV, maxV = p, p else
				minV = Vector3.new(math.min(minV.X,p.X), math.min(minV.Y,p.Y), math.min(minV.Z,p.Z))
				maxV = Vector3.new(math.max(maxV.X,p.X), math.max(maxV.Y,p.Y), math.max(maxV.Z,p.Z))
			end
		end
	end
	if minV then
		local c = (minV + maxV) * 0.5
		return Vector3.new(c.X, maxV.Y + 8, c.Z)
	end
	return nil
end

function M.teleportPlayerToWorld(player, sceneName)
	if not player or not player.Parent then return false, "玩家不存在" end
	local name = sceneName or currentTargetScene()
	pprint(string.format("[WorldPortal] teleportPlayerToWorld 调用：player=%s scene=%s placeId=%s PlaceId=%s IsStudio=%s",
		tostring(player.Name), tostring(name), tostring(Config.nextWorldPlaceId), tostring(game.PlaceId), tostring(RunService:IsStudio())))
	-- 优先跨 Place 传送（第二世界是独立的 Roblox Place）
	local placeId = tonumber(Config.nextWorldPlaceId)
	if placeId and placeId > 0 then
		-- 已经在本世界：不重复传送（防止被二次触发反复拉起）
		if placeId == game.PlaceId then
			return false, "已经在本世界"
		end
		-- Studio 的 Play 模式不支持跨 Place 传送（Teleport / TeleportAsync 都会报错），
		-- 给明确提示，避开“按了没反应”的误解
		if RunService:IsStudio() then
			if M.NotifyEvent then
				M.NotifyEvent:FireClient(player, { type = "log", msg = "Studio 的 Play 模式不支持跨 Place 传送，请发布后到正式服务器测试 " .. tostring(name) })
			end
			return false, "Studio 不支持跨 Place 传送"
		end
		local okT, errT = pcall(function()
			if TeleportService.TeleportAsync then
				TeleportService:TeleportAsync(placeId, { player })
			else
				TeleportService:Teleport(placeId, player)
			end
		end)
		if okT then
			if M.NotifyEvent then
				M.NotifyEvent:FireClient(player, { type = "log", msg = "正在传送到 " .. tostring(name) })
			end
			return true, nil
		end
		return false, "传送失败：" .. tostring(errT)
	end
	-- 未配置 PlaceId：回退到同 Place 内的同名场景
	local scene = findScene(name)
	if not scene then
		return false, string.format("目标场景 [%s] 尚未创建，且未配置 Config.nextWorldPlaceId", tostring(name))
	end
	local char = player.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart")
	if not hrp then return false, "角色尚未加载" end
	local pos = findSpawn(scene)
	if not pos then return false, "场景里没有可用落点" end
	hrp.CFrame = CFrame.new(pos)
	if M.NotifyEvent then
		M.NotifyEvent:FireClient(player, { type = "log", msg = string.format("已传送至 %s", tostring(name)) })
	end
	return true, nil
end

-- ==================== 实体文字板（随距离自然缩放，不锁屏幕尺寸） ====================
-- ==================== 文字板：薄板 + 无背景 SurfaceGui（参照 LaunchSite.Bridge.AirWall_N 的做法） ====================
-- AirWall 的参数：SurfaceGui(LightInfluence=0, PixelsPerStud=15, FixedSize) + TextLabel(BackgroundTransparency=1, GothamBold, 白色, TextScaled)
local function ensureSign()
	local tp = workspace:FindFirstChild("Teleport", true)
	if not tp then return end
	if tp:FindFirstChild(BOARD_NAME) then return end
	local ok, cf, size = pcall(function() return tp:GetBoundingBox() end)
	if not ok or not cf or not size then return end
	-- 薄板（0.1 厚，不遮挡不碰撞），放在模型顶部上方 3 studs
	local board = Instance.new("Part")
	board.Name = BOARD_NAME
	board.Size = Vector3.new(10, 3.2, 0.1)
	board.Transparency = 1
	board.Anchored = true
	board.CanCollide = false
	board.CanTouch = false
	board.CanQuery = false
	board.CFrame = cf * CFrame.new(0, size.Y * 0.5 + 3, 0)
	board.Parent = tp
	local function makeFace(face, offset)
		local sg = Instance.new("SurfaceGui")
		sg.Name = "SignGui_" .. tostring(face)
		sg.Face = face
		sg.CanvasSize = Vector2.new(500, 160)
		sg.LightInfluence = 0
		sg.AlwaysOnTop = false
		sg.SizingMode = Enum.SurfaceGuiSizingMode.PixelsPerStud
		sg.PixelsPerStud = 50
		sg.Parent = board
		local title = Instance.new("TextLabel")
		title.Size = UDim2.fromScale(1, 0.5)
		title.Position = UDim2.fromScale(0, 0.05)
		title.BackgroundTransparency = 1
		title.Font = Enum.Font.GothamBold
		title.TextScaled = true
		title.TextColor3 = Color3.new(1, 1, 1)
		title.Text = "TELEPORT"
		title.Parent = sg
		local sub = Instance.new("TextLabel")
		sub.Size = UDim2.fromScale(1, 0.3)
		sub.Position = UDim2.fromScale(0, 0.58)
		sub.BackgroundTransparency = 1
		sub.Font = Enum.Font.GothamBold
		sub.TextScaled = true
		sub.TextColor3 = Color3.new(1, 1, 1)
		sub.Text = currentTargetScene()
		sub.Parent = sg
	end
	makeFace(Enum.NormalId.Front)
	makeFace(Enum.NormalId.Back)
end
-- ==================== 挂上现成的按钮 ====================
local function ensureButton()
	local tp = workspace:FindFirstChild("Teleport", true)
	if not tp then
		pwarn("[WorldPortal] 未找到 workspace.Teleport")
		return
	end
	-- 按钮可能挂在模型内某个零件下（如 Teleport.Part.Space Station），递归找
	local prompt = tp:FindFirstChild(PROMPT_NAME, true)
	if not prompt or not prompt:IsA("ProximityPrompt") then
		pwarn("[WorldPortal] 未找到按钮 workspace.Teleport[\"" .. PROMPT_NAME .. "\"]（ProximityPrompt）")
		return
	end
	if prompt:GetAttribute("WorldPortalBound") then return end
	prompt:SetAttribute("WorldPortalBound", true)
	-- ProximityPrompt 只有挂在 BasePart 上才会显示（直接挂在 Model 上完全不出现），
	-- 这里把它挂到模型内体积最大的零件（门体中心），否则玩家靠近看不到任何交互提示
	if not prompt.Parent or not prompt.Parent:IsA("BasePart") then
		local best, bestVol = nil, 0
		for _, d in ipairs(tp:GetDescendants()) do
			if d:IsA("BasePart") then
				local v = d.Size.X * d.Size.Y * d.Size.Z
				if v > bestVol then best, bestVol = d, v end
			end
		end
		if best then
			prompt.Parent = best
			pprint("[WorldPortal] 按钮已挂载到零件 " .. best:GetFullName())
		else
			pwarn("[WorldPortal] Teleport 模型里没有 BasePart，按钮无法显示")
		end
	end
	prompt.Triggered:Connect(function(player)
		local w = Config.worlds and Config.worlds[Config.currentWorld or 1]
		if w and w.portalEnabled == false then
			if M.NotifyEvent then
				M.NotifyEvent:FireClient(player, { type = "log", msg = "Space Station is not available in this demo." })
			end
			return
		end
		pprint("[WorldPortal] 玩家 " .. tostring(player and player.Name) .. " 按下了传送按钮，目标：" .. tostring(currentTargetScene()))
		local okT, errT = M.teleportPlayerToWorld(player, currentTargetScene())
		if okT then
			pprint("[WorldPortal] 已发起传送（PlaceId=" .. tostring(Config.nextWorldPlaceId) .. "）")
		else
			pwarn("[WorldPortal] 传送未执行: " .. tostring(errT))
			if M.NotifyEvent then
				M.NotifyEvent:FireClient(player, { type = "log", msg = tostring(errT) })
			end
		end
	end)
	pprint("[WorldPortal] 已绑定按钮 Teleport[" .. PROMPT_NAME .. "]，目标：" .. currentTargetScene())
end

task.defer(function()
	ensureSign()
	ensureButton()
end)

return M
