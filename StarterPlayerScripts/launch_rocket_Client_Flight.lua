local DEBUG_CFLIGHT = false
local _rawPrint, _rawWarn = print, warn
local function cprint(...) if DEBUG_CFLIGHT then _rawPrint(...) end end
local function cwarn(...) if DEBUG_CFLIGHT then _rawWarn(...) end end
-- ============================================================
-- launch_rocket_Client_Flight.lua  （ModuleScript）  [拆分自 launch_rocket_Client.lua]
-- 功能模块：飞行体验（客户端）
--   相机跟随（v32：官方第三人称控制 + 空闲时刚体跟随，兼顾手感与延迟）、
--   视觉代理本地摆位（dead reckoning 速度外推+微校正，无克隆替身直接 PivotTo 真实火箭）、
--   RocketVisualEvent 广播处理（start/end/theta_stop）、火箭碰撞隔离与恢复、
--   飞行控制输入（Left/Right/Stop 按钮 + 键盘 A/D/←/→ + 按住心跳 + 失焦清理）
-- 放置：StarterPlayer > StarterPlayerScripts（与 Client_UI.lua、Client_Main.lua 同目录）
-- 装配：入口 LocalScript（Client_Main.lua）先 require Client_UI.lua（本模块 require 它拿 M 总线），
--       再 require 本模块；本模块把 startCameraFollow/stopCameraFollow/destroyVisualProxy
--       注册到 M 总线，供 UI 模块的广播回调延迟调用（事件触发晚于装配，安全）
-- 依赖 UI 模块导出：M.followRocket（UI boarding 广播写入火箭实例）/ M.flyingState /
--       M.findAny / M.flying / M.zoomCfg
-- ============================================================

local M = require(script.Parent.launch_rocket_Client_UI)

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local player = Players.LocalPlayer

-- ---------- 相机跟随火箭（登机观感：隐藏玩家，飞行中跟随火箭） ----------
local camera = workspace.CurrentCamera
local defaultCameraType = camera and camera.CameraType or Enum.CameraType.Custom

-- v7.4 已失效：Camera.CameraMinZoomDistance/CameraMaxZoomDistance 在 Roblox 中不是合法成员，
-- 赋值一直被 pcall 静默吞掉、从未生效（缩放范围无法经 Camera 属性控制），此处不再设置。

-- ==================== v32 相机方案：官方控制 + 空闲刚体跟随（当前实现） ====================
-- 目标：镜头里的火箭与中心轴位置相对静止；同时保留官方相机的自由控制手感。
-- 做法：登机/飞行期间恢复官方第三人称相机（CameraType=Custom、CameraSubject=火箭），
-- 玩家随时可用官方方式（右键/触屏拖动环绕、滚轮/双指缩放）控制视角；操作期间完全不写相机、
-- 不做任何跟随覆盖。松手后以“当前相机相对火箭的位姿”为基准，每帧合成：
--     camera.CFrame 由纯脚本轨道相机按 yaw/pitch/distance 直接计算
-- 相机与火箭刚体绑定，因此跟随阶段火箭与中心轴在画面里的相对位置不随网络复制延迟漂移；
-- 再次操作时释放基准，立刻交还官方相机。
-- 旧增量补偿（读 yaw 增量、用“上一帧相机位置 − 本帧火箭位置”求偏移）在高延迟下会把复制
-- 台阶的位移差混进半径/方位 → 镜头跟不上，已废弃，勿回退。
-- [已废弃] v29.3 旧方案说明（保留历史，勿参照实现）：
-- 全程保持官方相机（CameraType=Custom），玩家拖动/缩放由官方第三人称相机处理（官方操作逻辑）；
-- 飞行中 CameraSubject=火箭视觉体 Model（官方围绕火箭 → 画面钉中心）。
-- 实测教训：v29 增量叠加（RY(Δθ)*CFrame）被官方下一帧重算吞掉 → "和最初差不多"；
-- v29.1 累计角重建（位置 = 火箭位置 + RY(compAngle)*rel）→ 相机飞快绕火箭转（"补偿机制完全不对"）；
-- v29.2 纯位置跟随（rel 世界系固定）→ 火箭转弯时相机相对火箭方位不变、画面缺滚动补偿
-- （"补偿又没有了"）。
-- 正确做法（v29.3）：相机偏移 rel 取官方当前偏移（世界系、玩家拖动/缩放实时更新），
-- 仅绕垂直向上轴（Y 轴）以火箭绕圆心角（atan2 连续角）为基准旋转该偏移，再钉到火箭位置、
-- lookAt 火箭 → 火箭恒钉画面中心、障碍物沿圆弧滚动；不补偿 X/Z 轴，不做其他方向旋转。

-- ---------- [已废弃] 官方人物相机（CameraType=Custom + CameraSubject）：v31 起飞行期改用 Scriptable 刚体轨道 ----------
-- 旋转/缩放/防穿模全部交给 Roblox 官方第三人称相机。飞行中每帧把 CameraSubject 设为火箭视觉体
-- Model（登机=真实火箭、飞天=替身 Model），官方围绕火箭 GetPivot 中心观察；
-- 非飞行恢复 CameraSubject=玩家 Humanoid，跟随玩家。
-- v23：PrimaryPart 恒为服务端部署时创建的几何中心锚点（CameraAnchor，透明 1×1×1，位于
-- GetBoundingBox 中心）。官方相机 CameraSubject=Model 围绕 GetPivot（PrimaryPart）= 火箭几何中心，
-- 登机/飞行画面中心恒在火箭本体中心；不再依赖挂载父级（底部）或模板自带轴（模板实际无轴）。
-- ---------- v28 物理速度驱动（用户定案，替代 v27 本地公式摆位） ----------
-- 服务端推进帧每帧设 AssemblyLinearVelocity 驱动真实火箭（解锁+焊死+复制插值连续移动），
-- 客户端不再本地 PivotTo 摆位：真实火箭位置即视觉位置，相机围绕火箭跟随。
-- v28：物理速度驱动版——本地公式摆位（v27）已废弃：真实火箭由服务端物理积分驱动
-- （engage 解锁+焊死+每帧 AssemblyLinearVelocity，复制插值连续移动），客户端不再摆位。
-- proxyStates 仅作空壳，供 RocketVisualEvent 回调 / M 总线兼容调用（无实际摆位逻辑）。
local proxyStates = {}

-- ==================== 官方控制 + 空闲刚体跟随（v32） ====================
-- 空闲跟随基准 lockCF = 玩家松手瞬间“相机在火箭本地空间”的完整位姿；
-- 玩家操作期间不写相机，由官方相机全权处理。
local camRig = {
	active = false,
	controlUntil = 0,   -- 操作宽限截止时刻（os.clock）
	lockCF = nil,       -- 空闲时的刚体基准（火箭本地空间）
	touches = {},
	transActive = false,
	transT = 0,
	transFrom = nil,
	autoZoom = false,
	autoT = 0,          -- 首次自动对视角已持续时间
	distCatchUp = false,  -- 起飞后距离从地面遮挡值自然张开到 CAMERA_PAD_DIST
	catchDir = nil,
	userRotated = false,  -- 玩家自己转过视角：距离过渡沿玩家视线方向，不强行拉回登机角度
}
local CAM_HOLD = 0.15   -- 操作结束后多久恢复跟随（秒）
local AUTO_VIEW_SECONDS = 0.8   -- 登机首次自动对视角最长持续时间；之后完全交给官方相机
local CAMERA_PITCH_DEG = -60   -- 登机推荐视角（用户预设）：正后方，相机在火箭下方 60° 仰望
local CAMERA_PAD_DIST = 40     -- 登机推荐距离（用户预设，studs）：登机/飞行都瞄准 40，地面挡住时射线自然拉近
-- 客户端权威横移：客户端本地算角度并直接摆火箭 X/Z；Y 跟服务端 RocketHeight；服务端只校验。
local drive = {
	active = false, angle = 0, ctrl = 0, tap = 0,
	baseY = 0, scale = 50, lockH = 6, holdDeg = 60, tapDeg = 10,
	yaw0 = 0, angle0 = 0, lastT = nil, radius = 51, height = 0,
}

local function rocketMainPart(r)
	if not r then return nil end
	if r:IsA("BasePart") then return r end
	return r.PrimaryPart or r:FindFirstChildWhichIsA("BasePart")
end

local function rigTouchCount()
	local n = 0
	for _ in pairs(camRig.touches) do n = n + 1 end
	return n
end

local function markUserControl()
	camRig.controlUntil = os.clock() + CAM_HOLD
	camRig.lockCF = nil   -- 操作期间不做刚体跟随
end

local function isUserControlling()
	return os.clock() < camRig.controlUntil
		or UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton2)
		or rigTouchCount() > 0
end

-- 官方相机输入由默认相机脚本处理；这里只感知“用户正在操作”，操作期间不覆盖相机。
UserInputService.InputBegan:Connect(function(input, gpe)
	if not camRig.active then return end
	if input.UserInputType == Enum.UserInputType.MouseButton2 then
		markUserControl()
	elseif input.UserInputType == Enum.UserInputType.Touch and not gpe then
		camRig.touches[input] = true
		markUserControl()
	end
end)

UserInputService.InputChanged:Connect(function(input)
	if not camRig.active then return end
	if input.UserInputType == Enum.UserInputType.MouseMovement then
		if UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton2) then
			camRig.userRotated = true
			markUserControl()
		end
	elseif input.UserInputType == Enum.UserInputType.MouseWheel then
		markUserControl()
		camRig.distCatchUp = false
		camRig.userZoomed = true
	elseif input.UserInputType == Enum.UserInputType.Touch then
		if camRig.touches[input] then
			camRig.userRotated = true
			markUserControl()
		end
	end
end)

UserInputService.InputEnded:Connect(function(input)
	if input.UserInputType == Enum.UserInputType.MouseButton2 then
		markUserControl()
	elseif input.UserInputType == Enum.UserInputType.Touch then
		if camRig.touches[input] then
			camRig.touches[input] = nil
			markUserControl()
		end
	end
end)

local stopCameraFollow   -- 前置声明：updateFlightCamera 在火箭丢失时需要调用

-- v44：只用位置 + 偏航（Yaw）构造"水平"基准 CFrame——相机不跟随火箭倾斜/翻滚
local function flatCFrame(cf)
	local _, yaw, _ = cf.Rotation:ToEulerAnglesYXZ()
	return CFrame.new(cf.Position) * CFrame.Angles(0, yaw, 0)
end
local function driveUnlocked()
	local rocket = M.followRocket
	local h = rocket and rocket:GetAttribute("RocketHeight")
	if typeof(h) ~= "number" then return false end
	return h * (drive.scale or 50) >= (drive.lockH or 6)
end

-- ==================== 2026-11-29：客户端碰撞检测（视觉位置命中即上报） ====================
-- 服务端用复制后的物理位置判定，客户端领先/插值会造成：碰上了没反应、飞过去很久才响、
-- 空旷处冒出撞击。改为客户端用本地视觉位置做 AABB，命中即 FireServer(HitEvent, 实例)。
local HitEvent = ReplicatedStorage:FindFirstChild("HitEvent") or ReplicatedStorage:WaitForChild("HitEvent", 10)
local obsList, obsCursor = nil, 1
local obsHitAt = {}
local obsBuilding = false
local obsGenToken = 0
local terrainCfg, terrainScale = nil, 50
-- 2026-11-30：障碍改客户端每局本地生成（每人一套独立随机地图）
local function generateLocalObstacles(cfg, scale)
	if type(cfg) ~= "table" then return end
	local old = workspace:FindFirstChild("GeneratedObstacles")
	if old then old:Destroy() end
	obsList, obsCursor = nil, 1
	table.clear(obsHitAt)
	obsBuilding = true
	obsGenToken = obsGenToken + 1
	local myToken = obsGenToken
	local okT, TerrainGen = pcall(function()
		return require(ReplicatedStorage:WaitForChild("launch_rocket_TerrainGen"))
	end)
	if not okT or not TerrainGen then
		obsBuilding = false
		cwarn("[RocketIncremental] 客户端地形生成器缺失")
		return
	end
	task.spawn(function()
		local okG, err = pcall(function()
			TerrainGen.generate(cfg, workspace, scale or 50)
		end)
		if not okG then cwarn("[RocketIncremental] 客户端地形生成失败: " .. tostring(err)) end
		if myToken ~= obsGenToken then return end
		obsBuilding = false
		obsList, obsCursor = nil, 1
		table.clear(obsHitAt)
	end)
end
do
	local NotifyEvent = ReplicatedStorage:FindFirstChild("NotifyEvent")
	if NotifyEvent then
		NotifyEvent.OnClientEvent:Connect(function(data)
			if type(data) ~= "table" then return end
			if data.terrainGen then
				terrainCfg = data.terrainGen
				terrainScale = data.terrainScale or 50
			end
			-- 登机时生成本局障碍（倒计时 5 秒足够）；飞行结束不刷，下一次登机重刷
			if data.type == "boarding" and terrainCfg then
				generateLocalObstacles(terrainCfg, terrainScale)
			end
		end)
	end
end
local function buildClientObstacleList()
	local folder = workspace:FindFirstChild("GeneratedObstacles")
	if not folder then return nil end
	local roots = {}
	local function collect(f)
		for _, inst in ipairs(f:GetChildren()) do
			if inst:IsA("BasePart") or inst:IsA("Model") then
				roots[#roots + 1] = inst
			elseif inst:IsA("Folder") then
				collect(inst)
			end
		end
	end
	collect(folder)
	local list = {}
	for _, root in ipairs(roots) do
		local boxes = {}
		for _, d in ipairs(root:GetDescendants()) do
			if d:IsA("BasePart") and d.Name:sub(1, 6) == "Hitbox" then
				boxes[#boxes + 1] = { pos = d.Position, size = d.Size }
			end
		end
		if #boxes == 0 then
			if root:IsA("Model") then
				local ok, c, s = pcall(function()
					local cc, ss = root:GetBoundingBox()
					return cc, ss
				end)
				if ok and c then boxes[1] = { pos = c.Position, size = s } end
			elseif root:IsA("BasePart") then
				boxes[1] = { pos = root.Position, size = root.Size }
			end
		end
		if #boxes > 0 then
			local minY, maxY = math.huge, -math.huge
			for _, b in ipairs(boxes) do
				local lo = b.pos.Y - b.size.Y * 0.5
				local hi = b.pos.Y + b.size.Y * 0.5
				if lo < minY then minY = lo end
				if hi > maxY then maxY = hi end
			end
			local kind = string.find(root.Name, "Fueltank", 1, true) and "fuel" or "hard"
			list[#list + 1] = { inst = root, boxes = boxes, minY = minY, maxY = maxY, kind = kind, active = true }
		end
	end
	table.sort(list, function(a, b) return a.minY < b.minY end)
	return list
end
local function hideLocalObstacle(ob)
	local inst = ob.inst
	if not inst then return end
	local hidden = {}
	local function hide(d)
		if d:IsA("BasePart") or d:IsA("Decal") or d:IsA("Texture") then
			hidden[#hidden + 1] = { obj = d, t = d.Transparency }
			d.Transparency = 1
		end
	end
	if inst:IsA("BasePart") then hide(inst) end
	for _, d in ipairs(inst:GetDescendants()) do hide(d) end
	local respawn = (ob.kind == "fuel") and 8 or 3
	task.delay(respawn, function()
		if ob.inst ~= inst then return end
		ob.active = true
		for _, h in ipairs(hidden) do
			pcall(function() if h.obj and h.obj.Parent then h.obj.Transparency = h.t end end)
		end
	end)
end
local lastHitCheck = 0
local hitBoxCache = { size = nil, at = 0 }
local function clientHitCheck(rocket)
	if not HitEvent or not rocket or not rocket.Parent then return end
	if obsBuilding then return end
	local now = os.clock()
	-- 2026-12-01：碰撞检测限 30Hz，且包围盒只每 0.25s 重算一次（原来每帧 GetBoundingBox 会卡）
	if now - lastHitCheck < 0.033 then return end
	lastHitCheck = now
	if not obsList then
		obsList = buildClientObstacleList()
		obsCursor = 1
		table.clear(obsHitAt)
	end
	if not obsList then return end
	local rc = rocket:GetPivot().Position
	local rs = hitBoxCache.size
	if not rs or now - hitBoxCache.at > 0.25 then
		local ok, c, s = pcall(function() return rocket:GetBoundingBox() end)
		if ok and c and s then
			hitBoxCache.size = s
			hitBoxCache.at = now
			rs = s
		end
	end
	if not rs then return end
	-- 留 10% 余量，避免旋转后 AABB 变化导致漏判
	rs = Vector3.new(rs.X * 1.1, rs.Y * 1.1, rs.Z * 1.1)
	local rMinY, rMaxY = rc.Y - rs.Y * 0.5, rc.Y + rs.Y * 0.5
	while obsCursor <= #obsList and obsList[obsCursor].maxY < rMinY do
		obsCursor = obsCursor + 1
	end
	local now = os.clock()
	for i = obsCursor, #obsList do
		local ob = obsList[i]
		if ob.minY > rMaxY then break end
		local hit = false
		for _, b in ipairs(ob.boxes) do
			if math.abs(rc.X - b.pos.X) <= (rs.X + b.size.X) * 0.5
				and math.abs(rc.Y - b.pos.Y) <= (rs.Y + b.size.Y) * 0.5
				and math.abs(rc.Z - b.pos.Z) <= (rs.Z + b.size.Z) * 0.5 then
				hit = true
				break
			end
		end
		if hit and ob.active ~= false and (now - (obsHitAt[ob.inst] or 0)) > 0.6 then
			obsHitAt[ob.inst] = now
			ob.active = false
			hideLocalObstacle(ob)
			local hitPos
			pcall(function()
				hitPos = ob.inst:IsA("Model") and ob.inst:GetPivot().Position or ob.inst.Position
			end)
			HitEvent:FireServer(ob.kind, hitPos)
		end
	end
end
-- 客户端权威横移：每帧本地摆火箭；服务端读取复制后的角度做命中与钳制。
local function driveRocket()
	if not drive.active then return end
	local rocket = M.followRocket
	local pv = rocketMainPart(rocket)
	if not pv then return end
	local now = os.clock()
	local dt = drive.lastT and math.min(now - drive.lastT, 0.1) or 0
	drive.lastT = now
	local hKm = rocket:GetAttribute("RocketHeight")
	local radius = rocket:GetAttribute("RocketRadius")
	if drive.falling then
		-- 2026-11-30：坠落阶段继续本地驱动——同一加速度向下积分，画面不暂停
		drive.fallV = (drive.fallV or 0) + (drive.fallAccel or 10) * dt
		drive.height = math.max(0, (drive.height or 0) - drive.fallV * dt / (drive.scale or 50))
		hKm = drive.height
	elseif typeof(hKm) == "number" then
		drive.height = drive.height + (hKm - drive.height) * math.min(1, dt * 20)
	else
		hKm = drive.height or 0
	end
	hKm = drive.height
	if typeof(radius) == "number" then
		drive.radius = drive.radius + (radius - drive.radius) * math.min(1, dt * 20)
	else
		radius = drive.radius or 51
	end
	radius = drive.radius
	local baseY = drive.baseY or 0
	local heightStuds = hKm * (drive.scale or 50)
	if heightStuds >= (drive.lockH or 6) then
		if drive.tap ~= 0 then
			local s = drive.tap > 0 and 1 or -1
			local step = math.min(math.abs(drive.tap), 90 * dt)
			drive.tap = drive.tap - s * step
			drive.angle += math.rad(s * step)
		end
		drive.angle += -drive.ctrl * math.rad(drive.holdDeg or 60) * dt
	end
	local pos = Vector3.new(radius * math.cos(drive.angle), baseY + heightStuds, radius * math.sin(drive.angle))
	local spinYaw = (drive.yaw0 or 0) - (drive.angle - (drive.angle0 or 0))
	local tiltLat = rocket:GetAttribute("RocketTiltLat") or 0
	local tiltRad = rocket:GetAttribute("RocketTiltRad") or 0
	local sinP, cosP = math.sin(drive.angle), math.cos(drive.angle)
	local dirOut = Vector3.new(cosP, 0, sinP)
	local dirTan = Vector3.new(-sinP, 0, cosP)
	local tiltCF = CFrame.fromAxisAngle(dirOut, tiltLat) * CFrame.fromAxisAngle(-dirTan, tiltRad)
	pcall(function()
		pv.AssemblyLinearVelocity = Vector3.zero
		pv.AssemblyAngularVelocity = Vector3.zero
		pv.CFrame = CFrame.new(pos) * tiltCF * CFrame.Angles(0, spinYaw, 0)
	end)
	pcall(clientHitCheck, rocket)
end

local function isRocketStagePart(inst)
	local p = inst
	while p do
		if p:IsA("Model") and string.match(p.Name, "^Stage%d+$") then return true end
		p = p.Parent
	end
	return false
end

local function resolveCameraPos(targetPos, desiredPos)
	local delta = desiredPos - targetPos
	local len = delta.Magnitude
	if len < 1e-3 then return desiredPos end
	local unit = delta.Unit
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	-- 障碍物（云/气球/陨石…）整组不挡相机；原来只排除逐个撞到的，导致每帧射线扫 2000+ 件
	local gen = workspace:FindFirstChild("GeneratedObstacles")
	local ignore = {}
	if M.followRocket then table.insert(ignore, M.followRocket) end
	if player.Character then table.insert(ignore, player.Character) end
	if gen then table.insert(ignore, gen) end
	local origin = targetPos
	local remain = len
	local traveled = 0
	for _ = 1, 6 do
		params.FilterDescendantsInstances = ignore
		local hit = workspace:Raycast(origin, unit * remain, params)
		if not hit then return desiredPos end
		if gen and hit.Instance:IsDescendantOf(gen) then
			table.insert(ignore, hit.Instance)
			local step = hit.Distance + 0.05
			origin = origin + unit * step
			remain = remain - step
			traveled = traveled + step
			if remain <= 0 then return desiredPos end
		elseif isRocketStagePart(hit.Instance) then
			-- 分离后下落的 StageN 模型不能挡相机（否则分离瞬间相机被拽到旧箭体前）
			table.insert(ignore, hit.Instance)
			local step = hit.Distance + 0.05
			origin = origin + unit * step
			remain = remain - step
			traveled = traveled + step
			if remain <= 0 then return desiredPos end
		elseif hit.Instance:IsA("BasePart") and hit.Instance.Transparency >= 0.98 then
			-- 全透明不可见墙（发射场 AirWall 等）不能挡相机
			table.insert(ignore, hit.Instance)
			local step = hit.Distance + 0.05
			origin = origin + unit * step
			remain = remain - step
			traveled = traveled + step
			if remain <= 0 then return desiredPos end
		else
			return targetPos + unit * math.max(traveled + hit.Distance - 0.5, 1)
		end
	end
	return desiredPos
end

local function updateFlightCamera(dt)
	if not camRig.active then return end
	if workspace.CurrentCamera ~= camera then camera = workspace.CurrentCamera end
	if not camera then return end
	local rocket = M.followRocket
	local pv = rocketMainPart(rocket)
	if not pv then
		-- 分离瞬间可能短暂没有任何 BasePart / 模型正在重建：只要火箭模型还在就等下一帧，
		-- 不能立刻收回相机（收回后相机回到角色，飞行中再也不跟）
		if not rocket or not rocket.Parent then
			stopCameraFollow()
		end
		return
	end

	-- v74：分段分离后服务端重算了剩余箭体的几何中心，以“主件局部偏移”下发；
	-- 中心变化时重取一次基准（相机位置不跳，只是后续绕新中心跟随）。
	local centerOffset = rocket and rocket:GetAttribute("CameraCenterOffset")
	if typeof(centerOffset) ~= "Vector3" then centerOffset = Vector3.zero end
	local targetCF = pv.CFrame
	if centerOffset.Magnitude > 1e-3 then
		targetCF = pv.CFrame * CFrame.new(centerOffset)
	end
	if camRig.centerOffset ~= centerOffset then
		camRig.centerOffset = centerOffset
		if not camRig.autoZoom and not camRig.distCatchUp and not isUserControlling() then
			-- 分离后主件/中心会变：保持当前锁定距离（200 或玩家自己缩放的），沿设定视角重新对准新中心。
			-- 不能拿旧主件重算旧偏移（属性与 PrimaryPart 复制不同步时会算出 ~10 studs，整段飞行贴着火箭）。
			local lockDist = (camRig.lockCF and camRig.lockCF.Position.Magnitude) or CAMERA_PAD_DIST
			if lockDist < 1 then lockDist = CAMERA_PAD_DIST end
			local dir
			if camRig.userRotated then
				local delta = camera.CFrame.Position - targetCF.Position
				if delta.Magnitude > 1e-3 then dir = delta.Unit end
			end
			if not dir then
				local yaw = math.atan2(targetCF.Position.X, targetCF.Position.Z)
				local pitch = math.rad(CAMERA_PITCH_DEG)
				local cp = math.cos(pitch)
				dir = Vector3.new(math.sin(yaw) * cp, math.sin(pitch), math.cos(yaw) * cp)
			end
			local newPos = resolveCameraPos(targetCF.Position, targetCF.Position + dir * lockDist)
			camera.CFrame = CFrame.lookAt(newPos, targetCF.Position, Vector3.yAxis)
			camRig.lockCF = flatCFrame(targetCF):Inverse() * camera.CFrame
		else
			camRig.lockCF = nil
		end
	end

	-- 起飞阶段：角度固定，距离由地面/场景碰撞自然拉近，直到能放下设定距离后交给官方相机
	if camRig.autoZoom then
		-- 只做“最开始自动转到推荐视角”：玩家一操作就立刻释放；最长 AUTO_VIEW_SECONDS 后也释放
		camRig.autoT = (camRig.autoT or 0) + dt
		if isUserControlling() then
			camRig.autoZoom = false
			camRig.lockCF = nil
			return
		end
		local target = targetCF.Position
		local yaw = math.atan2(target.X, target.Z)
		local pitch = math.rad(CAMERA_PITCH_DEG)
		local dist = CAMERA_PAD_DIST
		local cp = math.cos(pitch)
		local dir = Vector3.new(math.sin(yaw) * cp, math.sin(pitch), math.cos(yaw) * cp)
		local desired = target + dir * dist
		local camPos = resolveCameraPos(target, desired)
		camera.CFrame = CFrame.lookAt(camPos, target, Vector3.yAxis)
		if (camPos - desired).Magnitude < 0.05 or camRig.autoT >= AUTO_VIEW_SECONDS then
			camRig.autoZoom = false
			camRig.lockCF = flatCFrame(targetCF):Inverse() * camera.CFrame
		end
		return
	end

	-- 起飞后距离过渡：视角保持登机时设定的「正后方 + CAMERA_PITCH_DEG」，距离始终瞄准
	-- CAMERA_PAD_DIST；被地面/建筑挡住时射线自然拉近（不穿模），升高后自然张开到设定距离。
	-- 玩家自己转过视角就沿玩家当前视线方向，只变化距离，不强行改视角。
	if camRig.distCatchUp and not isUserControlling() then
		local target = targetCF.Position
		local dir
		if camRig.userRotated then
			local delta = camera.CFrame.Position - target
			if delta.Magnitude > 1e-3 then dir = delta.Unit end
		end
		if not dir then
			local yaw = math.atan2(target.X, target.Z)
			local pitch = math.rad(CAMERA_PITCH_DEG)
			local cp = math.cos(pitch)
			dir = Vector3.new(math.sin(yaw) * cp, math.sin(pitch), math.cos(yaw) * cp)
		end
		camRig.catchDir = dir
		local desired = target + dir * CAMERA_PAD_DIST
		local resolved = resolveCameraPos(target, desired)
		camera.CFrame = CFrame.lookAt(resolved, target, Vector3.yAxis)
		if (resolved - desired).Magnitude < 0.05 then
			camRig.distCatchUp = false
			camRig.catchDir = nil
			camRig.lockCF = flatCFrame(targetCF):Inverse() * camera.CFrame
		end
		return
	end

	-- 玩家正在操作：官方相机全权处理，本帧不覆盖
	if isUserControlling() then
		camRig.lockCF = nil
		return
	end

	-- 松手/缩放结束后的第一帧：以官方相机当前位姿建立刚体基准，之后从该位置跟随
	if not camRig.lockCF then
		camRig.lockCF = flatCFrame(targetCF):Inverse() * camera.CFrame
	end
	local desired = flatCFrame(targetCF) * camRig.lockCF
	local resolved = resolveCameraPos(targetCF.Position, desired.Position)
	if (resolved - desired.Position).Magnitude > 0.01 then
		camera.CFrame = CFrame.lookAt(resolved, targetCF.Position, Vector3.yAxis)
	else
		camera.CFrame = desired
	end
end

RunService:BindToRenderStep("FlightClientDrive", Enum.RenderPriority.Camera.Value - 1, driveRocket)
RunService:BindToRenderStep("FlightCamRig", Enum.RenderPriority.Camera.Value + 1, updateFlightCamera)

-- v28：视觉代理空壳——物理驱动下真实火箭位置即视觉位置，无需本地状态。
local function createVisualProxy(rocket, data)
	proxyStates[rocket] = nil
end

local function destroyVisualProxy(rocket)
	-- 不 PivotTo 归位：真实火箭由服务端 disengage + resetRocketToHome 归位。
	proxyStates[rocket] = nil
end

-- v28：本地推进已删除——真实火箭由服务端物理积分驱动；
-- 客户端仅剩相机跟随与视觉事件空壳（下方原 v27 本地推进块整段废弃）。

-- v21：无替身，真实火箭本体即视觉体（v31 起相机直接读主零件 CFrame，不再经此函数）

-- v6.31.1：WaitForChild 带超时（最多 10 秒）——事件缺失/延迟时不再永久挂起阻塞本模块装配，
-- 否则 L750-752 的 M.stopCameraFollow 等写回永不执行，UI 侧 cancelBoarding 调用会抛 nil（问题2 深层根因）
local RocketVisualEvent = nil
do
	local deadline = os.clock() + 10
	while not RocketVisualEvent and os.clock() < deadline do
		RocketVisualEvent = ReplicatedStorage:FindFirstChild("RocketVisualEvent")
		if not RocketVisualEvent then task.wait(0.5) end
	end
-- ==================== v41：分离段本地视觉替身 ====================
-- 用户红线：分离段下落不能出现“掉下去又突然闪回来”（服务端复制抖动/丢包导致）。
-- 做法：服务端广播 stage_detach（带初速度 + 减速曲线参数），本机把服务端那段原件
-- **本地透明**（不复制），另克隆一份完全本地的替身，用与服务器同一套公式逐帧摆位。
-- 原件仍由服务端驱动（其他玩家看到的就是它），本机只看替身 → 绝对连续。
local stageFalls = {}
local function stageDecelAccelStud(e, speedStuds)
	local scale = e.scale or 100
	local vKm = math.max(speedStuds / scale, 1e-6)
	local dExp = e.decelExp or 1.2
	if e.gate and e.kv and e.tauHd and e.tauHd > 0 then
		if vKm > e.gate then return -(e.kv / e.tauHd) * scale end
		local tauL = math.max(e.tauL or 1, 0.05)
		return -(dExp / tauL) * (e.gate ^ (1 / dExp)) * (vKm ^ (1 - 1 / dExp)) * scale
	end
	local Tdec = math.max((e.fuelTime or 3) * (e.decelCoeff or 1), 0.1)
	local vEnd = math.max(e.vFuelEnd or 0, 1e-4)
	return -(dExp / Tdec) * (vEnd ^ (1 / dExp)) * (vKm ^ (1 - 1 / dExp)) * scale
end
local function stopStageFall(e)
	if e.proxy then pcall(function() e.proxy:Destroy() end) end
	for _, h in ipairs(e.hidden or {}) do
		pcall(function() if h.part and h.part.Parent then h.part.Transparency = h.t end end)
	end
end
local function clearStageFallsFor(rocket)
	for i = #stageFalls, 1, -1 do
		local e = stageFalls[i]
		if not rocket or e.rocket == rocket then
			stopStageFall(e)
			table.remove(stageFalls, i)
		end
	end
end
local function startStageFall(data)
	local src = data.stage
	if not src or not src.Parent then return end
	local ok, proxy = pcall(function() return src:Clone() end)
	if not ok or not proxy then return end
	for _, d in ipairs(proxy:GetDescendants()) do
		if d:IsA("BasePart") then
			d.Anchored = true
			d.CanCollide = false
			d.CanTouch = false
		end
	end
	-- vSep2：分离段替身不喷火——只有仍在推进的当前级才有火焰
	for _, d in ipairs(proxy:GetDescendants()) do
		if d:IsA("ParticleEmitter") then d.Enabled = false end
	end
	-- 隐藏服务端原件（只改本机，不复制到服务器）
	local hidden = {}
	for _, d in ipairs(src:GetDescendants()) do
		if d:IsA("BasePart") then
			hidden[#hidden + 1] = { part = d, t = d.Transparency }
			d.Transparency = 1
		end
	end
	if src:IsA("BasePart") then
		hidden[#hidden + 1] = { part = src, t = src.Transparency }
		src.Transparency = 1
	end
	proxy.Parent = workspace
	stageFalls[#stageFalls + 1] = {
		src = src, proxy = proxy, hidden = hidden, rocket = data.rocket,
		vx = data.vx or 0, vy = data.vy or 0, vz = data.vz or 0,
		scale = data.scale or 100, decelExp = data.decelExp or 1.2,
		decelCoeff = data.decelCoeff or 1, fuelTime = data.fuelTime or 3,
		vFuelEnd = data.vFuelEnd or 0,
		gate = data.gate, kv = data.kv, tauHd = data.tauHd, tauL = data.tauL,
		fallAccel = data.fallAccel or 10, switchV = data.switchV or 3,
	}
end
RunService.RenderStepped:Connect(function(dt)
	if #stageFalls == 0 then return end
	dt = math.min(dt, 0.1)
	for i = #stageFalls, 1, -1 do
		local e = stageFalls[i]
		-- 原件被服务端落地移出 / 替身丢失 → 清理
		if not e.src or not e.src.Parent or not e.proxy or not e.proxy.Parent then
			stopStageFall(e)
			table.remove(stageFalls, i)
			continue
		end
		local speed = math.sqrt(e.vx * e.vx + e.vy * e.vy + e.vz * e.vz)
		if not e.gravityMode and speed > e.switchV then
			local a = stageDecelAccelStud(e, speed)
			local ns = math.max(0, speed + a * dt)
			local k = (speed > 1e-6) and (ns / speed) or 0
			e.vx, e.vy, e.vz = e.vx * k, e.vy * k, e.vz * k
		else
			e.gravityMode = true
			e.vx = e.vx * 0.995
			e.vz = e.vz * 0.995
			e.vy = e.vy - e.fallAccel * dt
		end
		local off = Vector3.new(e.vx * dt, e.vy * dt, e.vz * dt)
		for _, d in ipairs(e.proxy:GetDescendants()) do
			if d:IsA("BasePart") then
				d.CFrame = d.CFrame + off
			end
		end
	end
end)
	if RocketVisualEvent then
		RocketVisualEvent.OnClientEvent:Connect(function(data)
			if not data or not data.rocket then return end
			if data.kind == "start" then
				-- 只在登机时定视角；起飞后不再强制改变相机
				-- 客户端权威横移初始化
				drive.active = data.clientDrive == true
				drive.falling = false
				drive.fallV = 0
				drive.angle = data.angle0 or 0
				drive.angle0 = data.angle0 or 0
				drive.ctrl = 0
				drive.tap = 0
				drive.lastT = nil
				drive.baseY = data.basePos and data.basePos.Y or 0
				drive.scale = data.scale or 50
				drive.lockH = data.inputLockH or 6
				drive.holdDeg = data.holdSpeedDeg or 60
				drive.tapDeg = data.tapStepDeg or 10
				drive.height = 0
				drive.radius = 51
				local pv0 = rocketMainPart(data.rocket)
				local yaw0 = data.rocket and data.rocket:GetAttribute("PlaceYaw")
				if yaw0 == nil and pv0 then
					local _, y = pv0.CFrame.Rotation:ToEulerAnglesYXZ()
					yaw0 = y
				end
				drive.yaw0 = yaw0 or 0
				-- v36：起飞瞬间服务端会把火箭摆正朝向（PivotTo lookAt）+ 抬离台面 2 stud，
				-- 脚本轨道相机不依赖 lockCF；起飞姿态由客户端 drive 控制
				createVisualProxy(data.rocket, data)
				obsList, obsCursor = nil, 1
				table.clear(obsHitAt)
				-- 兵底：若登机事件没拿到地形配置（旧服务端/时序），用 start 下发的配置生成
				if data.terrainGen and not workspace:FindFirstChild("GeneratedObstacles") then
					terrainCfg, terrainScale = data.terrainGen, data.terrainScale or 50
					generateLocalObstacles(terrainCfg, terrainScale)
				end
			elseif data.kind == "end" then
				destroyVisualProxy(data.rocket)
				clearStageFallsFor(data.rocket)   -- v41：飞行结束清掉分离段的本地替身
				obsList, obsCursor = nil, 1
				table.clear(obsHitAt)
			elseif data.kind == "stage_detach" then
				startStageFall(data)   -- v41：分离段改由本机克隆替身本地积分（见下方 RenderStepped）
			elseif data.kind == "theta_stop" then
				-- v27：本地公式模拟下无需处理——本机松手由输入状态即时停转（无滑行），
				-- 他人火箭指数平滑广播 θ 自然收敛停止。事件保留仅为兼容服务端旧广播。
			end
		end)
	else
		cwarn("[RocketIncremental] 10s 内未找到 RocketVisualEvent：跳过视觉事件绑定（本模块其余功能照常装配）")
	end
end

-- v19：相机与火箭碰撞隔离——官方相机围绕 subject 时对场景做碰撞，真实火箭飞行中
-- Transparency=1 隐藏但 CanCollide 仍生效（Anchored 透明部件同样挡相机），相机被透明
-- 箭体推挤是"视角远/钻体"的元凶。登机/飞行期间把真实火箭全部件 CanCollide=false，
-- 相机不再被火箭壳体阻挡；离机/飞行结束 restoreRocketCollision 恢复。只处理一次（标记）。
local collisionOffRocket = nil
-- v28.6 碰撞壳常量（须先于 disable/restoreRocketCollision 声明：函数体内引用按词法取局部变量）
local CAMERA_SHELL_NAME = "RocketCameraShell"
local collisionSnapshot = {}   -- v7.5：关闭碰撞时的各部件 CanCollide 原值快照（恢复时还原而非一律置 true）
local function disableRocketCollision(rocket)
	if not rocket or collisionOffRocket == rocket then return end
	collisionOffRocket = rocket
	pcall(function()
		collisionSnapshot = {}
		for _, p in ipairs(rocket:GetDescendants()) do
			if p:IsA("BasePart") and p.Name ~= CAMERA_SHELL_NAME then
				collisionSnapshot[p] = { collide = p.CanCollide, query = p.CanQuery }
				p.CanCollide = false
				p.CanQuery = false
			end
		end
	end)
end
local function restoreRocketCollision()
	if not collisionOffRocket then return end
	local rk = collisionOffRocket
	pcall(function()
		for _, p in ipairs(rk:GetDescendants()) do
			if p:IsA("BasePart") and p.Name ~= CAMERA_SHELL_NAME then
				local orig = collisionSnapshot[p]
				if typeof(orig) == "table" then
					p.CanCollide = orig.collide
					p.CanQuery = orig.query
				else
					p.CanCollide = (orig == nil) and true or orig
				end
			end
		end
	end)
	collisionSnapshot = {}
	collisionOffRocket = nil
end
-- v28.10：删除 v28.6-v28.9 的官方相机碰撞壳（RocketCameraShell）。
-- 原因：官方 Custom 相机对 CameraSubject 所属 Model 的内部件不做遮挡 raycast——壳挂在火箭
-- Model 下正是 subject 内部件，官方相机永远检测不到它（v28.8 纯壳方案实测必然穿模）。
-- v29：防穿与官方相机默认行为一致——Custom 相机围绕 Humanoid 有避障推出；
-- 围绕任意 Model 时官方不做内部遮挡 raycast，若出现穿模可后续再加轻量 AABB 推出（当前版本不做）。
-- 壳不再参与防穿，继续保留只会造成"壳没开相机碰撞"的误解与每帧 GetBoundingBox 额外开销。
-- CAMERA_SHELL_NAME 常量保留，供 disable/restoreRocketCollision 跳过判断。
local function startCameraFollow()
	camera = workspace.CurrentCamera
	if not camera then return end
	defaultCameraType = camera.CameraType

	local rocket = M.followRocket
	local pv = rocketMainPart(rocket)
	if not pv then
		-- 没有火箭：退化为官方人物相机
		camera.CameraType = Enum.CameraType.Custom
		local char = player and player.Character
		local humanoid = char and char:FindFirstChildOfClass("Humanoid")
		if humanoid then camera.CameraSubject = humanoid end
		return
	end

	disableRocketCollision(rocket)

	-- 官方第三人称相机接管：随时可拖动/缩放；空闲时由 updateFlightCamera 做刚体跟随
	camRig.active = true
	camRig.touches = {}
	local off0 = rocket:GetAttribute("CameraCenterOffset")
	if typeof(off0) ~= "Vector3" then off0 = Vector3.zero end
	camRig.centerOffset = off0
	camera.CameraType = Enum.CameraType.Custom
	camera.CameraSubject = rocket
	-- 推荐默认视角：正后方（背离圆心）+ 俯仰 -60°（相机在火箭中心下方仰望）+ 距离 40
	local target = pv.Position + off0
	local dist = CAMERA_PAD_DIST
	local pitch = math.rad(CAMERA_PITCH_DEG)
	local yaw = math.atan2(target.X, target.Z)   -- 径向朝外 = 火箭正后方
	local cp = math.cos(pitch)
	local dir = Vector3.new(math.sin(yaw) * cp, math.sin(pitch), math.cos(yaw) * cp)
	local camPos = resolveCameraPos(target, target + dir * dist)
	camera.CFrame = CFrame.lookAt(camPos, target, Vector3.yAxis)
	camRig.autoZoom = true
	camRig.autoT = 0
	camRig.distCatchUp = true
	camRig.catchDir = nil
	camRig.userZoomed = false
	camRig.userRotated = false
	camRig.lockCF = nil
	camRig.controlUntil = 0
end

stopCameraFollow = function(isSettle)
	camRig.active = false
	camRig.lockCF = nil
	camRig.centerOffset = nil
	camRig.touches = {}
	camRig.transActive = false
	camRig.transFrom = nil
	drive.active = false
	drive.ctrl = 0
	drive.tap = 0
	drive.lastT = nil
	M.followRocket = nil
	restoreRocketCollision()

	camera = workspace.CurrentCamera
	local cam = camera
	if not cam then return end
	local target = defaultCameraType or Enum.CameraType.Custom
	if target == Enum.CameraType.Scriptable then target = Enum.CameraType.Custom end
	local char = player and player.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart")
	local humanoid = char and char:FindFirstChildOfClass("Humanoid")
	if not (hrp and humanoid) then
		cam.CameraType = target
		if humanoid then cam.CameraSubject = humanoid end
		return
	end
	-- 2026-11-29：不再黑屏/冻结结算。
	-- isSettle=true：坠落结束、角色已传送 → 直接切回角色标准第三人称；
	-- 其他（下机/取消）：冻结当前画面，等角色被传送后再切（不黑屏）。
	local function snapToCharacter()
		cam.CameraType = target
		if humanoid then cam.CameraSubject = humanoid end
		if hrp then
			local look = hrp.CFrame.LookVector
			local flat = Vector3.new(look.X, 0, look.Z)
			if flat.Magnitude < 1e-3 then flat = Vector3.new(0, 0, 1) end
			flat = flat.Unit
			cam.CFrame = CFrame.lookAt(hrp.Position - flat * 14 + Vector3.new(0, 6, 0), hrp.Position + Vector3.new(0, 2, 0), Vector3.yAxis)
		end
	end
	if isSettle then
		-- 2026-11-30（用户要求）：飞行结束传送后，角色面朝圆心，相机切成标准第三人称并且在角色背后
		task.spawn(function()
			task.wait(0.25)
			char = player and player.Character
			hrp = char and char:FindFirstChild("HumanoidRootPart")
			humanoid = char and char:FindFirstChildOfClass("Humanoid")
			if hrp then
				local face = Vector3.new(-hrp.Position.X, 0, -hrp.Position.Z)
				if face.Magnitude < 0.01 then face = Vector3.new(0, 0, -1) end
				hrp.CFrame = CFrame.lookAt(hrp.Position, hrp.Position + face.Unit)
			end
			snapToCharacter()
		end)
		return
	end
	if not (hrp and humanoid) then
		snapToCharacter()
		return
	end
	cam.CameraType = Enum.CameraType.Scriptable
	task.spawn(function()
		local startPos = hrp.Position
		local t0 = os.clock()
		while os.clock() - t0 < 2.0 do
			task.wait(0.05)
			char = player and player.Character
			hrp = char and char:FindFirstChild("HumanoidRootPart")
			humanoid = char and char:FindFirstChildOfClass("Humanoid")
			if hrp and humanoid and humanoid.Health > 0 then
				if (hrp.Position - startPos).Magnitude > 10 then break end
				if os.clock() - t0 > 0.2 then break end
			end
		end
		if not cam or not cam.Parent then return end
		snapToCharacter()
	end)
end

-- v81：相机接口尽早注册（在下面还有一大段飞行输入/特效装配之前）——
-- Client_UI 的登机/下机回调可能在 Flight 剩余部分装配完成前触发，
-- 晚注册会表现为“登机后马上取消，相机还绑在火箭上”。
M.startCameraFollow = startCameraFollow
M.stopCameraFollow = stopCameraFollow
-- 2026-11-29：结算时只停本地驱动（火箭交给物理自由坠落），相机继续跟随到传送完
M.stopDriveKeepCamera = function()
	drive.active = false
	drive.ctrl = 0
	drive.tap = 0
	drive.lastT = nil
	drive.falling = false
end
-- 2026-11-30：结算后继续本地驱动坠落（同一加速度往下），避免停驱动造成的卡顿
M.startDriveFall = function(accelStuds)
	drive.falling = true
	drive.fallV = 0
	drive.fallAccel = accelStuds or 10
end

-- ---------- 以下变量仅供飞行控制（输入上报/心跳）使用，与相机无关 ----------
local moveKeyHeld = 0        -- 左右旋转输入按住计数（键盘/按钮按下+1、松开-1；<=0=已松手，立即退出补偿）
M.rotHeldLeft = false    -- 左旋转按钮当前按住标志（触屏兜底：Up 事件丢失时全局 InputEnded 强制清除）
M.rotHeldRight = false   -- 右旋转按钮当前按住标志
local heldKeys = {}          -- 当前按住的旋转键盘键集合（防系统键重复触发导致 moveKeyHeld 虚高、松手归不了 0）
local activeTouchCount = 0   -- 已废弃：多指门控在触摸事件配对失败时卡计数导致兜底永不触发（点一下右转根因），保留变量避免残留引用
local heartBeatDir = 0       -- 当前按住心跳方向（-1 左 / 1 右 / 0 无）：按住期间每 0.5s 重发按下，刷新服务端 lastMoveAt 防长按被超时误停
local heartBeatLoop = nil    -- 心跳协程句柄
local heartBeatKey = nil     -- 心跳来源键（键盘 KeyCode / nil=按钮）：物理状态自检用（IsKeyDown / MouseButton1）
local holdAudioToken = 0     -- 长按音效令牌：短按不启动 loop，松开/换向时作废旧令牌
-- 按住心跳：长按期间每 0.5s 重发一次按下事件，服务端据此持续刷新 lastMoveAt；
-- 若不刷新，服务端"输入超时权威兜底"（1.5s 无新事件强制清 ctrl）会把长按误判为 Up 丢失而掐停。
-- 定义须先于下方输入绑定（RenderStepped 回调引用本函数）
local function stopHoldHeartbeat()
	holdAudioToken = holdAudioToken + 1
	if M.stopMoveHold then M.stopMoveHold() end
	heartBeatDir = 0
	heartBeatKey = nil
	if heartBeatLoop then pcall(task.cancel, heartBeatLoop) end  -- task.spawn 返回的 thread 无 :Cancel()，须用 task.cancel 且 pcall 包裹防自取消抛错
	heartBeatLoop = nil
end
local function startHoldHeartbeat(dir, srcKey)
	if not drive.active then return end   -- 大厅走路按 A/D 不启动长按心跳/音效
	if heartBeatLoop and heartBeatDir == dir then return end  -- 同一方向已心跳，不重复启动
	stopHoldHeartbeat()
	heartBeatDir = dir
	heartBeatKey = srcKey
	-- 按住超过 0.18s 才启动长按 loop；短按只出 whoosh
	holdAudioToken = holdAudioToken + 1
	local tok = holdAudioToken
	task.delay(0.18, function()
		if tok == holdAudioToken and heartBeatDir == dir and drive.active then
			if M.startMoveHold then M.startMoveHold() end
		end
	end)
	heartBeatLoop = task.spawn(function()
		-- 本函数定义早于文件级 uis，须自行获取 UserInputService
		local uis = game:GetService("UserInputService")
		local missed = 0  -- 连续物理误判计数（防 Studio/焦点偶发 IsKeyDown 误判掐断长按）
		while heartBeatDir == dir do
			task.wait(0.5)
			-- 物理状态自检（防长按 InputEnded 丢失）：桌面端长按方向键偶发 Up 事件丢失，
			-- 导致 heldKeys 残留、心跳永不停止、服务端持续收到按下 → 火箭一直转。
			-- 每 0.5s 直接查物理键/鼠标状态：物理已松开即视为 Up 丢失，连续误判 3 次（约 1.5s）
			-- 才确认松手并清理退出（服务端 2.0s 输入超时权威兜底因此得以复位，后续按键恢复正常）。
			local physicallyHeld
			if heartBeatKey ~= nil then
				physicallyHeld = uis:IsKeyDown(heartBeatKey)
			else
				physicallyHeld = uis:IsMouseButtonPressed(Enum.UserInputType.MouseButton1)
			end
			-- 失焦保护：窗口失焦时 IsKeyDown 返回 false，若继续自检会把失焦误判为
			-- "物理已松开"→ 上报抬起+退出心跳 → 服务端清停（长按转一个角度就停）。
			-- 失焦期间跳过自检，由 WindowFocusReleased 统一清理。
			-- 连续失败计数：单次 IsKeyDown 偶发误判（如 Studio 焦点抖动）不立即掐断长按，
			-- 仅当连续 3 次自检均判定未按住（约 1.5s）才确认为真正松手，避免正常长按被提前清理。
			if not physicallyHeld and uis.WindowFocused then
				missed = missed + 1
			else
				missed = 0
			end
			if missed >= 3 then
				if heartBeatKey ~= nil then
					heldKeys[heartBeatKey] = nil
				else
					M.rotHeldLeft = false
					M.rotHeldRight = false
				end
				moveKeyHeld = 0
				M.MoveEvent:FireServer(dir, false)
				heartBeatDir = 0
				heartBeatKey = nil
				heartBeatLoop = nil
				break
			end
			if heartBeatDir == dir then M.MoveEvent:FireServer(dir, true) end
		end
	end)
end
local uis = game:GetService("UserInputService")
-- 视角拖动/缩放由本模块的刚体轨道相机自行处理（右键/触屏拖动、滚轮/双指缩放）。

-- rocketMainPart 已上移至相机段（startCameraFollow 需要在其词法作用域内引用）



-- 相机更新已由上方 BindToRenderStep("FlightCamRig") 每帧完成，此处不再维护 CameraSubject。

-- ==================== [已删除] 旧版官方相机增量补偿（v29.3） ====================
-- v31 起相机改为 Scriptable 刚体轨道（见文件上方「刚体轨道相机」），以下增量补偿已整体移除。
-- 旧法在高延迟下的问题：rel 取自“上一帧相机位置 − 本帧火箭位置”，跨复制台阶作差，
-- 位移差会被当成半径/方位变化混入旋转，延迟越大越明显。

-- ---------- 飞行控制（v3.1：左右控制接上功能——按钮/键盘按下抬起 → RemoteEvent 上报服务端权威计算） ----------
-- UI 设计（飞书文档区块四 FlyingFrame）：LeftButton（TextButton，左移，按住左移）、RightButton（TextButton，右移，按住右移）
local leftBtn = M.findAny(M.flying, {"LeftButton", "Left"}, "TextButton")
	or M.findAny(M.flying, {"LeftButton", "Left"}, "ImageButton")
local rightBtn = M.findAny(M.flying, {"RightButton", "Right"}, "TextButton")
	or M.findAny(M.flying, {"RightButton", "Right"}, "ImageButton")
local stopBtn = M.findAny(M.flying, {"StopEngine", "StopButton", "Stop"}, "ImageButton")
	or M.findAny(M.flying, {"StopEngine", "StopButton", "Stop"}, "TextButton")
	or M.findAny(M.flying, {"StopEngine", "StopButton", "Stop"}, "ImageButton")
if not leftBtn then cwarn("[RocketIncremental] 未找到左移按钮（候选：LeftButton/Left），按住左移将无响应") end
if not rightBtn then cwarn("[RocketIncremental] 未找到右移按钮（候选：RightButton/Right），按住右移将无响应") end
if not stopBtn then cwarn("[RocketIncremental] 未找到停止引擎按钮（候选：StopEngine/StopButton/Stop），停机将无响应") end
-- 左右移动按钮有自己的 whoosh/loop，不再叠 UI 通用点击音
pcall(function()
	if leftBtn then leftBtn:SetAttribute("NoClickSfx", true) end
	if rightBtn then rightBtn:SetAttribute("NoClickSfx", true) end
end)

-- 统一上报：按下/抬起 → MoveEvent:FireServer(dir, pressed)
-- dir = -1 左 / 1 右；pressed = true 按下（服务端立即步进 tapStepDeg）/ false 抬起（服务端清除该方向长按）
local function sendMove(dir, pressed)
	-- 不在飞行状态（大厅走路/登机中）不处理左右控制，也不发移动音/不上报服务端
	if not drive.active then return end
	-- 客户端权威：本地先记角度输入（按下 10° 步进 / 按住 60°/s），服务端只收同一事件做校验。
	if pressed then
		if drive.ctrl ~= dir then
			drive.ctrl = dir
			if driveUnlocked() then
				drive.tap += (dir > 0 and -1 or 1) * (drive.tapDeg or 10)
				if M.playMoveTap then M.playMoveTap() end
			end
		end
	elseif drive.ctrl == dir then
		drive.ctrl = 0
	end
	M.MoveEvent:FireServer(dir, pressed)
end

local function bindMove(btn, dir)
	if btn then
		btn.MouseButton1Down:Connect(function()
			sendMove(dir, true)
			moveKeyHeld = moveKeyHeld + 1
			if dir < 0 then M.rotHeldLeft = true else M.rotHeldRight = true end
			startHoldHeartbeat(dir, nil)
		end)
		btn.MouseButton1Up:Connect(function()
			sendMove(dir, false)
			moveKeyHeld = math.max(0, moveKeyHeld - 1)
			if dir < 0 then M.rotHeldLeft = false else M.rotHeldRight = false end
			if moveKeyHeld <= 0 then stopHoldHeartbeat() end
		end)
	end
end
bindMove(leftBtn, -1)
bindMove(rightBtn, 1)

-- 键盘 A/D、←/→ 同样上报（桌面端控制，与移动端按钮行为一致）
local function keyDir(key)
	if key == Enum.KeyCode.A or key == Enum.KeyCode.Left then return -1 end
	if key == Enum.KeyCode.D or key == Enum.KeyCode.Right then return 1 end
	return 0
end
UserInputService.InputBegan:Connect(function(input, gpe)
	-- 键盘方向键不因 gpe 被拦截（登机界面/按钮消费输入时 gpe=true，方向键仍须响应；
	-- 长按方向键后 Up 丢失的根因之一就是 Began 被 gpe 拦截导致状态不同步）。
	-- 但聊天框聚焦时仍忽略（玩家打字不应触发旋转）。
	if input.UserInputType == Enum.UserInputType.Keyboard and keyDir(input.KeyCode) ~= 0 then
		if uis:GetFocusedTextBox() then return end
	elseif gpe then
		return
	end
	if input.UserInputType == Enum.UserInputType.Keyboard then
		local d = keyDir(input.KeyCode)
		if d ~= 0 and not heldKeys[input.KeyCode] then
			heldKeys[input.KeyCode] = true
			moveKeyHeld = moveKeyHeld + 1
			sendMove(d, true)
			startHoldHeartbeat(d, input.KeyCode)
		end
	end
end)
UserInputService.InputEnded:Connect(function(input, gpe)
	if input.UserInputType == Enum.UserInputType.Keyboard then
		-- 键盘抬起不检查 gpe：键已物理松开，无论 UI 是否消费都必须清理并上报服务端，
		-- 否则 Up 被拦截时 heldKeys/moveKeyHeld 归不了 0、服务端收不到抬起 → 松手仍在转。
		local d = keyDir(input.KeyCode)
		if d ~= 0 and heldKeys[input.KeyCode] then
			-- 双键同按心跳切换：松开的键正是当前心跳来源键且仍有其他键按着时，
			-- 先停旧心跳，再按剩余键按 keyDir 重启心跳，确保双键同时按时心跳方向正确切换
			-- （否则心跳仍按已松开方向刷新服务端 lastMoveAt → 超时兜底永不生效）。
			if heartBeatKey == input.KeyCode and moveKeyHeld > 0 then
				stopHoldHeartbeat()
			end
			heldKeys[input.KeyCode] = nil
			moveKeyHeld = math.max(0, moveKeyHeld - 1)
			sendMove(d, false)
			if heartBeatKey == input.KeyCode and moveKeyHeld > 0 then
				for k in pairs(heldKeys) do
					local dd = keyDir(k)
					if dd ~= 0 then startHoldHeartbeat(dd, k) end
				end
			end
			if moveKeyHeld <= 0 then stopHoldHeartbeat() end
		end
	end
	-- 触屏/鼠标抬起兜底：按钮 MouseButton1Up 在手指滑出按钮/多指误触时可能丢失，
	-- 导致 moveKeyHeld 归不了 0、服务端收不到抬起 → 火箭一直转、相机不跟手。
	-- 全局 InputEnded 必定触发，看到"仍按住的标志"就强制清除（正常 Up 已清标志，不会重复减）。
	-- 不检查 gpe：按钮消费的输入 gpe=true，但"手指已抬起"是物理事实，仍须清除按住状态。
	-- 无条件清除（不再用 activeTouchCount 多指门控）：门控依赖触摸事件严格配对，一旦配对失败
	-- 计数卡住，兜底永远不触发 → 点一下就一直转。多指滑动画视角被误清只是旋转提前停（再按即可），
	-- 远好于 Up 丢失后无限旋转。
	if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
		if M.rotHeldLeft then
			M.rotHeldLeft = false
			moveKeyHeld = math.max(0, moveKeyHeld - 1)
			sendMove(-1, false)
		end
		if M.rotHeldRight then
			M.rotHeldRight = false
			moveKeyHeld = math.max(0, moveKeyHeld - 1)
			sendMove(1, false)
		end
		if moveKeyHeld <= 0 then stopHoldHeartbeat() end
	end
end)

-- 失焦清理：窗口失焦时 IsKeyDown 不可靠（返回 false 会误判"物理已松开"→ 上报抬起+退出心跳
-- → 服务端清停，长按转一个角度就停）。失焦期间玩家无法继续按住飞行，统一清空全部按住状态，
-- 并对当前按住的方向（左 -1 / 右 1，用 M.rotHeldLeft/M.rotHeldRight 判断）向服务端上报抬起，
-- 避免心跳/按住状态残留到重新聚焦后造成误判。
UserInputService.WindowFocusReleased:Connect(function()
	if M.rotHeldLeft then M.MoveEvent:FireServer(-1, false) end
	if M.rotHeldRight then M.MoveEvent:FireServer(1, false) end
	heldKeys = {}
	moveKeyHeld = 0
	M.rotHeldLeft = false
	M.rotHeldRight = false
	stopHoldHeartbeat()
end)

-- 2026-12-01：FullCharge/HalfCharge 三档按钮已废弃，客户端只保留 StopEngine（点击即结算）
if stopBtn then
	stopBtn.MouseButton1Click:Connect(function() -- v11: 停止引擎按钮恢复"点击即结束飞行"（不再切滑行档）
		M.StopEvent:FireServer("end") end)
end

-- ==================== 注册到 M 总线（供 Client_UI 广播回调延迟调用） ====================
M.destroyVisualProxy = destroyVisualProxy

return M
