local DEBUG_AMBIENT = false
local _rawPrint, _rawWarn = print, warn
local function aprint(...) if DEBUG_AMBIENT then _rawPrint(...) end end
local function awarn(...) if DEBUG_AMBIENT then _rawWarn(...) end end
-- ============================================================
-- launch_rocket_Server_Ambient.lua  （ModuleScript）  [无玩家区域自动发射 · 多机器人]
-- 放置：ServerScriptService（与 Config / Server_Data / Server_Scene / Server_Flight 同目录）
-- 装配：入口脚本 launch_rocket_Server_Main.lua 最后 require 本模块
--       （依赖 Config / Server_Data / Server_Scene / Server_Flight 已按序装配）
--
-- 需求（用户口径）：
--   场景里「没有玩家的 Pad 区域」持续上演自动发射：
--     随机挑一枚机库火箭 → 搬到发射台 → 点火发射（推力/燃料/等级随机取某个玩家的存档数据）
--     → 飞到顶后隐没归位 → 再挑一个无玩家区域，如此反复。
--   · 保持约一半的区域是活跃的：活跃数 = min(按人数查表, 空 Pad 数 × activeRatio)
--   · 1 个玩家 → 3 个机器人；大于 3 个玩家 → 只留 1 个机器人（Config.ambient.botCountByPlayers 可改）
--   · 多个机器人不同步发射：首轮随机错开 + 全局发射闸门（两次发射至少隔 minLaunchGap 秒）
--
-- 设计要点：
--   1) 只复用场景里已有的背景火箭（RocketBackground=true 的 BgRocket_*），不新建模型——
--      与 Scene 的背景填充/玩家部署零冲突（不进 rocketStates、不参与玩家归属）。
--   2) 「无玩家」判定：没有任何玩家的 profile.launchPad 指向该 Pad，且没有玩家角色站在
--      Pad 方形安全区（padSafeHalfSize）内 —— 只用于「挑区域」。
--      演出一旦开始（火箭已搬到台上/正在飞），只有「该 Pad 被分配给玩家」才会中断；
--      玩家只是走近、站在旁边都不会让台上的火箭凭空消失（旧版会，属于 bug）。
--   3) 每个机器人独占一个 Pad（workers 之间互不抢台子），Pad 一旦被玩家占用就换区域。
--   4) 飞行沿用 v28/v30 物理驱动方案（M.engageRocketPhysics + 每帧 AssemblyLinearVelocity），
--      客户端靠物理插值看到连续轨迹；若 Flight 未导出物理函数则回退 PivotTo 摆位。
--   5) 轨迹公式与玩家飞行完全同源（加速段/减速段解析式，绕世界原点公转）。
-- ============================================================

local M = require(script.Parent.launch_rocket_Server_Data)
local Config = require(script.Parent.launch_rocket_Config)

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

-- ==================== 参数（默认值兜底；正式调参请改 Config.ambient） ====================
local raw = Config.ambient or {}
local AmbientCfg = {
	enabled = (raw.enabled ~= false),
	botCountByPlayers = raw.botCountByPlayers or {
		{ maxPlayers = 1,  bots = 3 },
		{ maxPlayers = 2,  bots = 2 },
		{ maxPlayers = 3,  bots = 2 },
		{ maxPlayers = 99, bots = 1 },
	},
	activeRatio = raw.activeRatio or 0.5,
	resyncInterval = raw.resyncInterval or 2,
	firstDelay = raw.firstDelay or 6,
	staggerMax = raw.staggerMax or 3,
	minLaunchGap = raw.minLaunchGap or 1.2,
	maxLaunchGap = raw.maxLaunchGap or 3.0,
	simulChance = raw.simulChance or 0.15,
	spreadGrowPerLaunch = raw.spreadGrowPerLaunch or 0.05,
	spreadMax = raw.spreadMax or 7,
	gapMin = raw.gapMin or 3,
	gapMax = raw.gapMax or 9,
	countdown = raw.countdown or 5,     -- 到台后点火倒计时秒数（与玩家点 broost 后的 5→1 一致）
	fadeTime = raw.fadeTime or 0.6,
	spinDegPerSec = raw.spinDegPerSec or 0,
	launchCoeff = raw.launchCoeff or 1.1,
	padSafeHalfSize = raw.padSafeHalfSize or 22,
	maxRocketId = raw.maxRocketId,      -- 机器人可用最高型号（nil = 自动取当前世界能达到的最大型号）
	logEnabled = (raw.logEnabled == true),   -- v36：默认关闭（机器人每轮都打一条太刷屏，排查时显式设 true）
}

local function log(fmt, ...)
	if AmbientCfg.logEnabled then
		aprint(string.format("[RocketAmbient] " .. fmt, ...))
	end
end

-- ==================== 场景结构读取 ====================
local function maxPads()
	return (Config.launchSite and Config.launchSite.maxPads) or 8
end

local function siteRoot()
	return workspace:FindFirstChild((Config.launchSite and Config.launchSite.folderName) or "LaunchSite")
end

local function padModel(idx)
	local root = siteRoot()
	if not root or not M.findChildCI then return nil end
	return M.findChildCI(root, "Pad_" .. idx)
end

-- 该 Pad 是否已被某个玩家「分配」（profile.launchPad 命中）——一旦命中，Scene 会把玩家火箭部署上去，
-- 机器人必须让位（这是唯一需要中断演出的条件）。
local function padAssigned(idx)
	for _, profile in pairs(M.profiles or {}) do
		if profile and profile.launchPad == idx then
			return true
		end
	end
	-- 兜底：该区域已经有「玩家自己的火箭」（带 OwnerUserId、非背景火箭）也算被占用。
	-- 读档是异步的，profile.launchPad 可能比火箭部署晚一拍，光看 profiles 会漏判，
	-- 导致机器人和玩家抢同一个台子。
	for _, rk in ipairs(workspace:GetChildren()) do
		if rk:IsA("Model")
			and rk:GetAttribute("RocketPadIdx") == idx
			and rk:GetAttribute("RocketBackground") ~= true
			and rk:GetAttribute("OwnerUserId") ~= nil then
			return true
		end
	end
	return false
end

-- 是否有玩家角色站在该 Pad 上（发射台 30×30 的方形范围 + 余量）。
-- 用「沿径向 / 切向」的方形判定而不是圆形半径：8 个 Pad 中心只相隔 39 studs，
-- 用大半径圆会把隔壁几个台一起判成占用（1 个玩家在线时可选区域会莫名变少）。
local function padHasPlayerNear(idx)
	local top = M.launchPadTopCenter and M.launchPadTopCenter(idx)
	if not top then return false end
	local r = math.sqrt(top.X * top.X + top.Z * top.Z)
	if r < 1e-3 then return false end
	local dirX, dirZ = top.X / r, top.Z / r
	local tngX, tngZ = -dirZ, dirX
	local half = AmbientCfg.padSafeHalfSize
	for _, p in ipairs(Players:GetPlayers()) do
		local char = p.Character
		local hrp = char and char:FindFirstChild("HumanoidRootPart")
		if hrp then
			local dx = hrp.Position.X - top.X
			local dz = hrp.Position.Z - top.Z
			if math.abs(dx * dirX + dz * dirZ) <= half and math.abs(dx * tngX + dz * tngZ) <= half then
				return true
			end
		end
	end
	return false
end

-- Pad 是否「不适合开始新一轮演出」：已分配给玩家，或有玩家站在附近。
-- 注意：这个判定只用于「挑区域」；演出一旦开始（已搬到发射台），只有 padAssigned 才会中断，
-- 玩家走近不会让火箭凭空消失——否则会出现「玩家一靠近，台上的火箭直接不见了」。
local function padOccupied(idx)
	return padAssigned(idx) or padHasPlayerNear(idx)
end

-- 当前「无玩家」的 Pad 数量（决定机器人上限）
local function countFreePads()
	local n = 0
	for idx = 1, maxPads() do
		if padModel(idx) and not padOccupied(idx) then
			n += 1
		end
	end
	return n
end

-- ==================== 火箭数据（随机取某个玩家） ====================
local function thrustAt(id)
	if id and Config.rocketExtraThrust and Config.rocketExtraThrust[id] ~= nil then return Config.rocketExtraThrust[id] end
	if id and Config.rocketThrust[id] ~= nil then return Config.rocketThrust[id] end
	if id and Config.rocketThrust11_13 then return Config.rocketThrust11_13[id - 10] end
	return 0.18
end

local function fuelTimeAt(id)
	if id and Config.fuelTime[id] ~= nil then return Config.fuelTime[id] end
	if id and Config.fuelTime8_10 then return Config.fuelTime8_10[id - 7] end
	return 3
end

-- 当前世界「能达到」的最高火箭型号：
--   Config.stages 里每个阶段都标了「到达该阶段需要的型号」，取最大值＝这个世界最终能到的型号
--   （世界1 = 10）。想压低机器人规格就用 AmbientCfg.maxRocketId 手动封顶。
local function worldMaxRocketId()
	if AmbientCfg.maxRocketId and AmbientCfg.maxRocketId > 0 then
		return math.min(AmbientCfg.maxRocketId, #Config.rocketThrust)
	end
	local maxId = 1
	for _, st in ipairs(Config.stages or {}) do
		if type(st.rocket) == "number" and st.rocket > maxId then maxId = st.rocket end
	end
	for _, id in ipairs(Config.worldRocketIds or {}) do
		if type(id) == "number" and id > maxId then maxId = id end
	end
	return math.max(1, math.min(maxId, #Config.rocketThrust))
end

-- 随机挑一份「发射数据」：**不借用玩家存档**，只在「当前世界能达到的型号」里随机
-- （型号 1~worldMaxRocketId / 燃料 1~7 / 等级 1~6），机器人属性与在线玩家完全解耦。
local function pickLaunchData()
	local ridMax = worldMaxRocketId()
	local fidMax = math.min(#Config.fuelTime, 7)
	return {
		rocketId = math.random(1, math.max(ridMax, 1)),
		fuelId = math.random(1, math.max(fidMax, 1)),
		level = math.random(1, math.min(Config.maxLevel or 6, 6)),
		source = "随机",
	}
end

-- ==================== 机库火箭（复用 Scene 的背景火箭） ====================
-- rocketInfo[rk] = { pad, slot, homeCF, baseTrans, promptStates, busy, data }
local rocketInfo = {}

local function collectPadRockets(idx)
	local out = {}
	for _, rk in ipairs(workspace:GetChildren()) do
		if rk:IsA("Model")
			and rk:GetAttribute("RocketBackground") == true
			and rk:GetAttribute("RocketPadIdx") == idx then
			table.insert(out, rk)
		end
	end
	return out
end

local function ensureInfo(rk, idx)
	local info = rocketInfo[rk]
	if info then return info end
	info = {
		pad = idx,
		slot = rk:GetAttribute("RocketSlot"),
		homeCF = rk:GetPivot(),
		baseTrans = {},
		promptStates = {},
		busy = false,
	}
	for _, d in ipairs(rk:GetDescendants()) do
		if d:IsA("BasePart") then
			info.baseTrans[d] = d.Transparency
		elseif d:IsA("ProximityPrompt") then
			info.promptStates[d] = d.Enabled
		end
	end
	rocketInfo[rk] = info
	return info
end

local function pruneInfo()
	for rk in pairs(rocketInfo) do
		if not rk.Parent then
			rocketInfo[rk] = nil
		end
	end
end

local function setPrompts(rk, info, enabled)
	if not info then return end
	for prompt, orig in pairs(info.promptStates) do
		pcall(function()
			if prompt.Parent then
				prompt.Enabled = enabled and orig or false
			end
		end)
	end
end

-- ==================== 透明度淡入淡出 ====================
local function setAlpha(rk, info, a)
	if not info then return end
	for part, base in pairs(info.baseTrans) do
		pcall(function()
			if part.Parent then
				part.Transparency = base + (1 - base) * a
			end
		end)
	end
end

local function fadeRocket(rk, info, fromA, toA, dur)
	local steps = math.max(1, math.floor((dur or 0.5) * 30))
	for i = 1, steps do
		setAlpha(rk, info, fromA + (toA - fromA) * (i / steps))
		task.wait((dur or 0.5) / steps)
	end
end

-- ==================== 搬运：机库 → 发射台 ====================
-- 直接复用 Scene 的 animateMoveToPad（机库 → 抬升 → 道路中心线 → 沿轴到发射台中心 → 落下），
-- 保证机器人和玩家的搬运动作完全一致。中断条件：机器人被停 / 火箭被回收 / 该 Pad 被分配给玩家。
-- （玩家只是走近不中断——搬运中火箭在半空，让他搬完更自然）
local function moveToPad(rk, idx, w)
	if not rk.Parent or not M.animateMoveToPad then return false end
	local lastCheck = 0
	local function abort()
		if (w and w.stop) or not rk.Parent then return true end
		local now = os.clock()
		if now - lastCheck > 0.4 then
			lastCheck = now
			if padAssigned(idx) then return true end
		end
		return false
	end
	return M.animateMoveToPad(rk, idx, abort)
end

-- ==================== 发射参数（与 Server_Flight 同源） ====================
-- 推力 thrust = 型号推力 × 等级倍率 × 发射系数；燃料 fuelTime
-- 理论高度 H = thrust × fuelTime² × curveCoeff；vMax = thrust × fuelTime
-- 加速段：v = vMax·p^a，h = H·accelWeight·p^(a+1)（p = t/fuelTime）
-- 减速段：v = vFuelEnd·(1-q)^d，h = H·(accelWeight + (1-(1-q)^(d+1))·(1-accelWeight))
local function launchParams(data)
	local thrust = thrustAt(data.rocketId) * (Config.levelMult[data.level] or 1) * AmbientCfg.launchCoeff
	local fuelTime = fuelTimeAt(data.fuelId)
	local vMax = thrust * fuelTime
	-- B方案：对称分段减速（与 Server_Flight/Client_AmbientFX 同源）
	-- vMax>GATE 时四段：加速低速段 → 加速高速段(直线至 vMax) → 减速高速段 → 慢飘段；
	-- vMax≤GATE 时退化为旧两段（curveCoeff 高度）。
	-- 2026-11-29：曲线参数只取 modelCurves（按火箭型号）
	local modelId = (Config.rocketModelByThrust and Config.rocketModelByThrust[data.rocketId]) or 1
	local mc = (Config.modelCurves and Config.modelCurves[modelId]) or Config.modelCurves[1]
	local aExp = mc.a or 2.5
	local dExp = mc.d or 0.8
	local dCoeff = mc.c or 1.1
	local curveCoeff = 1 / (aExp + 1) + dCoeff / (dExp + 1)
	local GATE = Config.gateSpeed / (Config.scaleStudsPerKm or 50)   -- 分界以 studs/s 计（200studs/s=4km/s），÷scale 回 km/s（内部 vMax/f.v 为 km/s 域）
	local quad = vMax > GATE
	local height, quadP
	if quad then
		local pa = mc.pa or 0.4
		local pd = mc.pd or 0.25
		local kv = vMax - GATE
		-- v4.1：与 Server_Flight 同源的 sv 平滑（余量 0~2 km/s 内高速段从 0 长出）
		local sv = 1
		if kv < 2 then
			local x = math.clamp(kv / 2, 0, 1)
			sv = x * x * (3 - 2 * x)
		end
		local t0 = (1 - pa * sv) * fuelTime
		local tauHa = pa * fuelTime * sv
		local Tdec = dCoeff * fuelTime
		local tauHd = Tdec * pd * sv
		local tauL = Tdec - tauHd
		local HaccLow = GATE * t0 / (aExp + 1)
		local HT = HaccLow + tauHa * (GATE + kv / 2)
		local HdecHigh = tauHd * (vMax - kv / 2)
		height = HT + HdecHigh + tauL * GATE / (dExp + 1)
		quadP = {
			T = fuelTime, t0 = t0, tauHa = tauHa, Tdec = Tdec,
			tauHd = tauHd, tauL = tauL, GATE = GATE, kv = kv,
			a = aExp, d = dExp, vMax = vMax,
			HaccLow = HaccLow, HT = HT, HdecHigh = HdecHigh, Hmax = height,
		}
	else
		local accelWeight = (1 / (aExp + 1)) / (1 / (aExp + 1) + dCoeff / (dExp + 1))
		height = thrust * fuelTime * fuelTime * curveCoeff
		quadP = nil
	end
	return {
		thrust = thrust,
		fuelTime = fuelTime,
		vMax = vMax,
		heightTotal = height,
		quad = quad,           -- B方案：四段模式标记
		quadP = quadP,         -- B方案：四段派生参数（quad=false 时 nil）
		gateSpeed = GATE,      -- B方案：广播给客户端复刻用
		accelHighRatio = mc.pa or 0.4,
		decelHighRatio = mc.pd or 0.25,
		accelExponent = aExp,
		decelExponent = dExp,
		decelTimeCoeff = dCoeff,
		accelWeight = (quad and 0) or ((1 / (aExp + 1)) / (1 / (aExp + 1) + dCoeff / (dExp + 1))),
		level = data.level or 1,
		rocketId = data.rocketId or 1,
		fuelId = data.fuelId or 1,
	}
end

-- B方案：速度域四段采样（与 Server_Flight 推进循环同源；P=params.quadP）
local function quadVH(t, P)
	if t <= P.t0 then
		local q = math.max(0, math.min(t / math.max(P.t0, 1e-6), 1))
		return P.GATE * (q ^ P.a), P.HaccLow * (q ^ (P.a + 1))
	elseif t <= P.T then
		local u = math.max(0, math.min((t - P.t0) / math.max(P.tauHa, 1e-6), 1))
		local v = P.GATE + P.kv * u
		local h = P.HaccLow + P.tauHa * (P.GATE * u + P.kv * u * u / 2)
		return v, h
	else
		local tt = t - P.T
		if tt <= P.tauHd then
			local u = math.max(0, math.min(tt / math.max(P.tauHd, 1e-6), 1))
			local v = P.vMax - P.kv * u
			local h = P.HT + P.vMax * tt - P.kv * P.tauHd * u * u / 2
			return v, h
		elseif tt < P.Tdec then
			local q2 = math.max(0, math.min((tt - P.tauHd) / math.max(P.tauL, 1e-6), 1))
			local v = P.GATE * ((1 - q2) ^ P.d)
			local h = P.HT + P.HdecHigh + P.tauL * P.GATE * (1 - (1 - q2) ^ (P.d + 1)) / (P.d + 1)
			return v, h
		else
			return 0, P.Hmax
		end
	end
end

-- 向所有客户端广播机器人火箭的演出状态（客户端据此挂同款特效/音效）
--   kind = "ambient_ignite"  到台点火倒计时开始（预喷 + 引擎待机音）
--   kind = "ambient_launch"  起飞（尾焰全开 + 引擎/风声随速度）
--   kind = "ambient_end"     结束（清理特效/音效）
local function broadcastVisual(kind, rk, params)
	if not (M.RocketVisualEvent and rk) then return end
	pcall(function()
		M.RocketVisualEvent:FireAllClients({
			kind = kind,
			rocket = rk,
			fuelTime = params.fuelTime,
			vMax = params.vMax,
			heightTotal = params.heightTotal,
			accelWeight = params.accelWeight,
			accelExponent = params.accelExponent,
			decelExponent = params.decelExponent,
			decelTimeCoeff = params.decelTimeCoeff,
			gateSpeed = params.gateSpeed,           -- B方案：客户端复刻四段轨迹用
			accelHighRatio = params.accelHighRatio,
			decelHighRatio = params.decelHighRatio,
			level = params.level,
			scale = Config.scaleStudsPerKm or 100,
			inputLockH = params.inputLockH,
		})
	end)
end

-- ==================== 发射飞行 ====================
local function flyRocket(rk, idx, info, w)
	local params = info.params or launchParams(info.data or pickLaunchData())
	info.params = params
	local fuelTime = params.fuelTime
	local vMax = params.vMax
	local heightTotal = params.heightTotal
	local aExp = params.accelExponent
	local dExp = params.decelExponent
	local dCoeff = params.decelTimeCoeff
	local accelWeight = params.accelWeight
	local scale = Config.scaleStudsPerKm or 100

	local pv = rk.PrimaryPart or rk:FindFirstChildWhichIsA("BasePart")
	if not pv then return end
	local basePos = rk:GetPivot().Position
	local baseRot = rk:GetPivot().Rotation   -- v64：起飞时的台上朝向（兜底分支保位用）
	local radius = math.max(math.sqrt(basePos.X * basePos.X + basePos.Z * basePos.Z), 1)
	local angle = math.atan2(basePos.Z, basePos.X)
	local omega = math.rad(AmbientCfg.spinDegPerSec)

	local usePhys = typeof(M.engageRocketPhysics) == "function"
	if usePhys then
		pcall(function() M.engageRocketPhysics(rk, nil) end)
		-- v64（用户拍板）：起飞**保持发射台上的朝向**，不再 lookAt 转向圆心。
		-- 旧实现把每枚火箭的 -Z 强转向圆心（放置时是 +X 朝圆心）→ 起飞瞬间凭空拧 90°。
		pcall(function()
			pv.AssemblyLinearVelocity = Vector3.new()
			pv.AssemblyAngularVelocity = Vector3.new()
		end)
		-- v65（关键）：刚性锁竖直。土星五号（75 studs 细长）解除锚定后重心会把它拽倒，
		-- 实测 BgRocket_3_4 / 5_4 起飞 tilt 冲到 50°/40°（用户看到“横着起飞”）。
		-- AssemblyAngularVelocity=0 只锁角速度、没有回正力，倒了就永远倒着。
		-- 用 AlignOrientation(RigidityEnabled) 刚性锁姿态：只保留台上 yaw，位置仍由速度驱动。
		pcall(function()
			local _, y0, _ = baseRot:ToEulerAnglesYXZ()
			local att = pv:FindFirstChild("ZZUprightAtt")
			if not att then
				att = Instance.new("Attachment")
				att.Name = "ZZUprightAtt"
				att.Parent = pv
			end
			local ao = pv:FindFirstChild("ZZUprightAlign")
			if not ao then
				ao = Instance.new("AlignOrientation")
				ao.Name = "ZZUprightAlign"
				ao.Mode = Enum.OrientationAlignmentMode.OneAttachment
				ao.Attachment0 = att
				ao.RigidityEnabled = true
				ao.Parent = pv
			end
			ao.CFrame = CFrame.Angles(0, y0, 0)
		end)
	end

	-- 起飞保护期高度（P2 台面烟随离台高度渐熄用）：取火箭包围盒高度
	if not params.inputLockH then
		local lockH = Config.inputLockThreshold or 6
		local okB, _, sB = pcall(function() return rk:GetBoundingBox() end)
		if okB and sB then lockH = math.max(lockH, sB.Y) end
		params.inputLockH = lockH
	end
	-- 广播起飞：客户端据此进入飞行特效/音效（与玩家 flying_start 等价）
	broadcastVisual("ambient_launch", rk, params)

	local totalT = fuelTime * (1 + dCoeff)
	local t = 0
	local vFuelEnd = 0
	local lastCheck = 0
	while t < totalT do
		local dt = RunService.Heartbeat:Wait()
		if (w and w.stop) or not rk.Parent then return end
		t += dt

		local v, h
		if params.quad and params.quadP then
			-- B方案：四段采样（同源）
			v, h = quadVH(t, params.quadP)
			if t <= fuelTime then vFuelEnd = v end
		elseif t <= fuelTime then
			local p = math.max(0, math.min(t / fuelTime, 1))
			v = vMax * (p ^ aExp)
			h = heightTotal * (accelWeight * (p ^ (aExp + 1)))
			vFuelEnd = v
		else
			local q = math.max(0, math.min((t - fuelTime) / (fuelTime * dCoeff), 1))
			v = vFuelEnd * ((1 - q) ^ dExp)
			h = heightTotal * (accelWeight + (1 - (1 - q) ^ (dExp + 1)) * (1 - accelWeight))
		end
		angle += omega * dt

		if usePhys then
			-- 径向纠偏：把物理半径拉回起飞半径（圆心=世界原点），防长时间公转漂移
			local px, pz = pv.Position.X, pv.Position.Z
			local pr = math.sqrt(px * px + pz * pz)
			local rx, rz = 0, 0
			if pr > 1e-3 then
				local err = radius - pr
				if math.abs(err) > 0.05 then
					local c = math.clamp(err * 2, -80, 80)
					rx, rz = px / pr * c, pz / pr * c
				end
			end
			local tanV = omega * radius
			pcall(function()
				pv.AssemblyLinearVelocity = Vector3.new(
					-math.sin(angle) * tanV + rx,
					v * scale + workspace.Gravity * dt,
					math.cos(angle) * tanV + rz
				)
				-- v64（用户拍板）：飞行中**不自转**——保持台上朝向（与玩家火箭一致）
				pv.AssemblyAngularVelocity = Vector3.new(0, 0, 0)
			end)
		else
			local pos = Vector3.new(radius * math.cos(angle), basePos.Y + h * scale, radius * math.sin(angle))
			-- v64：兜底分支同样保持台上朝向（旧写法 CFrame.new(pos) 会把旋转清零）
			pcall(function() rk:PivotTo(CFrame.new(pos) * baseRot) end)
		end

		-- 只有「该 Pad 被分配给玩家」才提前收尾（玩家只是走近/站在旁边不影响，飞行照常）
		if os.clock() - lastCheck > 0.5 then
			lastCheck = os.clock()
			if padAssigned(idx) then
				log("Pad%d 已分配给玩家，提前收尾", idx)
				break
			end
		end
	end
end

-- ==================== 归位（无论成功失败都执行） ====================
local function resetRocket(rk, info)
	-- 先通知所有客户端收尾（清理特效/音效），无论火箭是否还在
	if info and info.params then
		broadcastVisual("ambient_end", rk, info.params)
		info.params = nil
	end
	if not rk.Parent then return end
	-- v65：清理起飞姿态锁，避免约束残留到下一轮部署
	do
		local pv0 = rk.PrimaryPart or rk:FindFirstChildWhichIsA("BasePart")
		if pv0 then
			for _, nm in ipairs({ "ZZUprightAlign", "ZZUprightAtt" }) do
				local o = pv0:FindFirstChild(nm)
				if o then pcall(function() o:Destroy() end) end
			end
		end
	end
	-- 搬运阶段就中断（火箭没离开机库）：只恢复显示，不做淡出淡入
	local moved = (rk:GetPivot().Position - info.homeCF.Position).Magnitude > 1
	if not moved then
		if typeof(M.disengageRocketPhysics) == "function" then
			pcall(function() M.disengageRocketPhysics(rk) end)
		end
		setAlpha(rk, info, 0)
		setPrompts(rk, info, true)
		return
	end
	local pv = rk.PrimaryPart or rk:FindFirstChildWhichIsA("BasePart")
	if pv then
		pcall(function()
			pv.AssemblyLinearVelocity = Vector3.new()
			pv.AssemblyAngularVelocity = Vector3.new()
		end)
	end
	-- 先收物理（重新锚定 → 当场定住，不会被重力拽下来），再淡出 → 归位 → 淡入
	if typeof(M.disengageRocketPhysics) == "function" then
		pcall(function() M.disengageRocketPhysics(rk) end)
	end
	fadeRocket(rk, info, 0, 1, AmbientCfg.fadeTime)
	pcall(function() rk:PivotTo(info.homeCF) end)
	fadeRocket(rk, info, 1, 0, AmbientCfg.fadeTime)
	setPrompts(rk, info, true)
end

-- ==================== 发射节奏闸门 ====================
-- 目标手感：开局几枚挨得比较近（1~2 秒一个），随着发射次数增加逐渐拉开间隔，
-- 偶尔还会"撞车"同时发射两枚。
--   · simulChance 概率直接放行 → 同时发射
--   · 否则等 基础间隔(minLaunchGap~maxLaunchGap) + 已发射次数 × spreadGrowPerLaunch（封顶 spreadMax）
-- 排队期间若该区域被分配给玩家则放弃本次发射。
local lastLaunchAt = -1e9
local launchCount = 0

local function waitLaunchSlot(w, idx)
	if (w and w.stop) then return false end
	-- 偶尔同时发射：跳过闸门
	if math.random() < AmbientCfg.simulChance then
		lastLaunchAt = os.clock()
		launchCount += 1
		return true
	end
	local need = AmbientCfg.minLaunchGap
		+ math.random() * math.max(0, AmbientCfg.maxLaunchGap - AmbientCfg.minLaunchGap)
		+ math.min(AmbientCfg.spreadMax, launchCount * AmbientCfg.spreadGrowPerLaunch)
	while not (w and w.stop) do
		if padAssigned(idx) then return false end
		local gap = os.clock() - lastLaunchAt
		if gap >= need then
			lastLaunchAt = os.clock()
			launchCount += 1
			return true
		end
		task.wait(math.max(0.05, math.min(0.25, need - gap)))
	end
	return false
end

-- ==================== 机器人（每个机器人独占一个 Pad） ====================
local workers = {}

local function pickPadFor(w)
	local busy = {}
	for _, other in ipairs(workers) do
		if other ~= w and other.pad then busy[other.pad] = true end
	end
	local function gather(skipLast)
		local list = {}
		for idx = 1, maxPads() do
			if not busy[idx]
				and not (skipLast and idx == w.lastPad)
				and padModel(idx)
				and not padOccupied(idx)
				and #collectPadRockets(idx) > 0 then
				table.insert(list, idx)
			end
		end
		return list
	end
	-- 先排除自己上一轮用过的区域（尽量换台子），没有可选再放宽
	local list = gather(true)
	if #list == 0 then list = gather(false) end
	if #list == 0 then return nil end
	return list[math.random(#list)]
end

local function pickRocket(idx)
	local list = {}
	for _, rk in ipairs(collectPadRockets(idx)) do
		local info = ensureInfo(rk, idx)
		if info and not info.busy then
			table.insert(list, rk)
		end
	end
	if #list == 0 then return nil end
	return list[math.random(#list)]
end

-- 一个完整周期：挑区域 → 挑火箭 → 搬运 → 排队 → 发射 → 归位
local function runOneCycle(w)
	local idx = pickPadFor(w)
	if not idx then return false end
	local rk = pickRocket(idx)
	if not rk then return false end
	local info = rocketInfo[rk]
	if not info then return false end

	info.busy = true
	info.data = pickLaunchData()
	setPrompts(rk, info, false)
	w.pad = idx
	w.lastPad = idx

	log("Pad%d 机器人开工：%s（数据来源：%s 型号%d 燃料%d 等级%d）",
		idx, rk.Name, info.data.source, info.data.rocketId, info.data.fuelId, info.data.level)

	local ok, err = pcall(function()
		local moved = moveToPad(rk, idx, w)
		if not moved then return end                      -- 中断（玩家进入/被回收/机器人被停）
		if w.stop or padAssigned(idx) then return end
		if not waitLaunchSlot(w, idx) then return end      -- 与其他机器人错峰
		-- 与玩家流程一致：到台后进入点火倒计时（玩家是点 broost 触发；机器人不会点，直接开始 5→1）
		info.params = launchParams(info.data)
		broadcastVisual("ambient_ignite", rk, info.params)  -- 客户端：预喷特效 + 引擎待机音
		local t0 = os.clock()
		while os.clock() - t0 < AmbientCfg.countdown do
			if w.stop or padAssigned(idx) or not rk.Parent then return end
			task.wait(0.1)
		end
		if w.stop or padAssigned(idx) or not rk.Parent then return end
		flyRocket(rk, idx, info, w)
	end)

	pcall(function() resetRocket(rk, info) end)             -- 无论成功失败都归位
	info.busy = false
	w.pad = nil
	if not ok then
		awarn("[RocketAmbient] 机器人本轮异常（已归位）：" .. tostring(err))
	end
	return ok
end

local function spawnWorker()
	local w = { stop = false, pad = nil, lastPad = nil }
	table.insert(workers, w)
	w.thread = task.spawn(function()
		-- 首轮随机错开 0~staggerMax 秒：不要错开太多，否则凑不出"开局挨着发射"的效果
		task.wait(math.random() * AmbientCfg.staggerMax)
		while not w.stop do
			local ok, launched = pcall(runOneCycle, w)
			if w.stop then break end
			if not ok then
				task.wait(3)
			elseif launched then
				local span = math.max(0, AmbientCfg.gapMax - AmbientCfg.gapMin)
				task.wait(AmbientCfg.gapMin + math.random() * span)
			else
				task.wait(2)   -- 没有可用区域/火箭，稍后再试
			end
		end
		w.pad = nil
		w.dead = true      -- 供调度循环回收（正常不会死，异常兜底）
	end)
	return w
end

local function stopAllWorkers()
	for _, w in ipairs(workers) do
		w.stop = true
	end
	table.clear(workers)
end

-- ==================== 目标机器人数 ====================
-- 在线人数 → 查表得到基础值；再用「全部 Pad 数 × activeRatio」封顶（保证约一半区域活跃），
-- 同时不超过当前真正空着的 Pad 数（空位不够就少开几个，不会出现机器人抢不到台子）。
local function desiredBotCount()
	local n = #Players:GetPlayers()
	if n <= 0 then return 0 end                 -- 没人在线，不用演给谁看
	local base = 0
	for _, row in ipairs(AmbientCfg.botCountByPlayers) do
		base = row.bots or base
		if n <= (row.maxPlayers or 0) then break end
	end
	local freePads = countFreePads()
	local cap = math.min(freePads, math.floor(maxPads() * AmbientCfg.activeRatio))
	return math.max(0, math.min(base, cap))
end

-- ==================== 调度循环 ====================
task.spawn(function()
	task.wait(AmbientCfg.firstDelay)
	while true do
		local ok, err = pcall(function()
			if not AmbientCfg.enabled or not (M.launchSiteEnabled and M.launchSiteEnabled()) then
				stopAllWorkers()
				task.wait(2)
				return
			end
			pruneInfo()
			-- 回收已结束的机器人（正常不会发生，兜底防「占着名额不干活」）
			for i = #workers, 1, -1 do
				if workers[i].dead then
					table.remove(workers, i)
				end
			end
			local target = desiredBotCount()
			-- 多了：从末尾停掉（被停的机器人会自行中断当前周期并归位）
			while #workers > target do
				local w = table.remove(workers)
				if w then w.stop = true end
			end
			-- 少了：补新的（新机器人自带随机首轮延迟）
			while #workers < target do
				spawnWorker()
			end
		end)
		if not ok then
			awarn("[RocketAmbient] 调度异常：" .. tostring(err))
		end
		task.wait(AmbientCfg.resyncInterval)
	end
end)

Players.PlayerAdded:Connect(function()
	task.delay(1, function() pcall(pruneInfo) end)
end)
Players.PlayerRemoving:Connect(function()
	task.delay(2, function() pcall(pruneInfo) end)
end)

-- ==================== 导出（调试/其它模块可查） ====================
M.Ambient = {
	cfg = AmbientCfg,
	workers = workers,
	rocketInfo = rocketInfo,
	isPadOccupied = padOccupied,
	collectPadRockets = collectPadRockets,
	desiredBotCount = desiredBotCount,
}

aprint("[RocketIncremental] 无玩家区域自动发射已装配（多机器人版）：Ambient")
return M
