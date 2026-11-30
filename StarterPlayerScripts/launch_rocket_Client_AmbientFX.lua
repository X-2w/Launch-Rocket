-- ============================================================
-- launch_rocket_Client_AmbientFX.lua （ModuleScript）［机器人火箭：音效 + 震动 + 事件调度］
-- 放置：StarterPlayer > StarterPlayerScripts（与 Client_UI / Client_FX / Client_Main 同目录）
-- 装配：Client_Main 里 require 一次即可（自己监听 RocketVisualEvent，无需外部调用）
--
-- 作用：让「无玩家区域的机器人火箭」和玩家自己的火箭**看起来/听起来完全一样**。
-- 特效部分**不再复刻**：直接 require launch_rocket_Client_FX，用 FX.newDriver()
-- 复用玩家同一套粒子驱动（引擎火焰 + dust 气流 + P2 发射台烟）。
-- **以后改特效/参数只改 Client_FX 的 CFG，本文件无需再动特效。**
--
-- 本文件只保留机器人独有部分：
--   ① 服务端解析公式 computeSpeedHeight（算喷量/音量输入，与 Server_Ambient 同源）
--   ② 位置化引擎声 + 按离台距离的音量衰减
--   ③ 镜头震动（发射台范围内）
--   ④ 事件调度（ambient_ignite / ambient_launch / ambient_end）+ muteInactive
--
-- 事件（服务端 Server_Ambient 广播，所有客户端都能收到）：
--   kind = "ambient_ignite"  到台开始点火倒计时 → 建 driver，按预喷档喷烟 + 引擎待机音
--   kind = "ambient_launch"  起飞 → 尾焰全开，进入飞行档，按解析公式逐帧驱动
--   kind = "ambient_end"     结束 → 清特效/音效
-- ============================================================

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Players = game:GetService("Players")

local RocketVisualEvent = ReplicatedStorage:WaitForChild("RocketVisualEvent")
local localPlayer = Players.LocalPlayer

-- 玩家同一套特效驱动（唯一真源）
local FX = require(script.Parent.launch_rocket_Client_FX)

-- 镜头震动（可选依赖：模块不存在时不影响特效）
local Shake = nil
local mShake = script.Parent and script.Parent:FindFirstChild("launch_rocket_Client_CameraShake")
if mShake then
	local ok, mod = pcall(require, mShake)
	if ok then Shake = mod end
end

-- UI 总线（可选依赖）：用来判断本地玩家是否已经飞天——飞天期间不参与机器人的震动
local UI = nil
local mUI = script.Parent and script.Parent:FindFirstChild("launch_rocket_Client_UI")
if mUI then
	local ok, mod = pcall(require, mUI)
	if ok then UI = mod end
end

local function localPlayerFlying()
	return (UI and UI.flyingState == true)
end

-- ==================== 引擎声（机器人独有） ====================
-- 与 Client_Audio 同一个引擎声（位置化播放：靠得近才听得见，飞高自然消失）
local AUDIO = { engine = 5199136449 }
local VOLUME = {
	engine = 1.6,
	engineFloor = 0.55,
	engineIdle = 0.9,
}

local function primaryOf(rocket)
	if not rocket then return nil end
	if rocket:IsA("BasePart") then return rocket end
	return rocket.PrimaryPart or rocket:FindFirstChildWhichIsA("BasePart")
end

local function makeEngineSound(rocket)
	local pv = primaryOf(rocket)
	if not pv then return nil end
	local snd = Instance.new("Sound")
	snd.Name = "FX_AmbientEngine"
	snd.SoundId = "rbxassetid://" .. tostring(AUDIO.engine)
	snd.Looped = true
	snd.Volume = VOLUME.engineIdle
	-- 线性衰减更好预测：30 studs 内满音量，600 studs 外听不见
	snd.RollOffMode = Enum.RollOffMode.Linear
	snd.RollOffMinDistance = 30
	snd.RollOffMaxDistance = 600
	snd.Parent = pv
	snd:Play()
	return snd
end

-- 玩家脚下的参考点（角色优先，没有角色就用相机）
local function playerRefPos()
	local char = localPlayer and localPlayer.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart")
	if hrp then return hrp.Position end
	local cam = workspace.CurrentCamera
	return cam and cam.CFrame.Position or nil
end

-- 统一的「离开发射台的程度」0~1（震动用小范围，声音用大范围）
local function padProximity(rocket, pad, edgeMul, minNear, maxHeight)
	if not pad then return 0 end
	local ref = playerRefPos()
	if not ref then return 0 end
	local lp = pad.CFrame:PointToObjectSpace(ref)
	local half = (pad.Size and pad.Size.X * 0.5) or 15
	local edge = half * edgeMul
	local m = math.max(math.abs(lp.X), math.abs(lp.Z))
	if m >= edge then return 0 end
	local near = minNear + (1 - minNear) * (1 - m / edge)
	local pv = primaryOf(rocket)
	local h = 0
	if pv then
		h = math.max(0, pv.Position.Y - (pad.Position.Y + (pad.Size and pad.Size.Y * 0.5 or 0.5)))
	end
	if maxHeight and h >= maxHeight then return 0 end
	return near * (1 / (1 + h / 60))
end

-- 台内很强烈：边缘 0.7 → 中心 1.0；maxHeight 以上不震
local function padShakeFactor(rocket, pad, maxHeight)
	return padProximity(rocket, pad, 1.35, 0.7, maxHeight)
end

-- 声音范围：和震动同一条衰减曲线，但范围放大到 3.2 倍半边长；声音不设高度上限
local function padSoundFactor(rocket, pad)
	return padProximity(rocket, pad, 3.2, 0.12)
end

-- 找最近的发射台（机器人侧音效/震动的台面判定用；P2 台面烟由 FX driver 内部自建）
local function findLaunchPad(rocket)
	local site = workspace:FindFirstChild("LaunchSite")
	if not site or not rocket then return nil end
	local rp = primaryOf(rocket)
	if not rp then return nil end
	local best, bestDist = nil, math.huge
	for _, child in ipairs(site:GetChildren()) do
		if child.Name:match("^Pad_") then
			local pad = child:FindFirstChild("LaunchPad")
			if pad then
				local d = (pad.Position - rp.Position).Magnitude
				if d < bestDist then
					bestDist = d
					best = pad
				end
			end
		end
	end
	return best
end

-- ==================== 实例表：一枚机器人火箭一份 ====================
-- instances[rocket] = {
--   rocket, params, phase = "ignite"/"flying", launchAt,
--   fx = FX driver（特效，与玩家同一套逻辑）, pad, sound, level, fxScale,
-- }
local instances = {}

local function destroyInstance(inst)
	if not inst then return end
	if inst.fx then
		inst.fx:cleanup()
		inst.fx:destroyP2()
		inst.fx = nil
	end
	if inst.sound then
		pcall(function()
			inst.sound:Stop()
			inst.sound:Destroy()
		end)
		inst.sound = nil
	end
end

local function buildInstance(rocket, params)
	if not rocket or not rocket.Parent then return nil end
	local old = instances[rocket]
	if old then
		destroyInstance(old)
		instances[rocket] = nil
	end
	local inst = {
		rocket = rocket,
		params = params,
		phase = "ignite",
		launchAt = 0,
		fx = FX.newDriver(),
		pad = nil,
		sound = nil,
		level = params.level or 1,
		fxScale = FX.computeFxScale(rocket),
	}
	instances[rocket] = inst

	-- 特效：复用玩家同一套 driver（模型自带火焰 + dust + P2 台面烟），
	-- 采集后全级喷火（机器人无级分离广播）但先置 0，等点火/飞行驱动
	inst.fx:capture(rocket)
	inst.fx:applyFlame(0, true)
	inst.fx:applyDust(0)
	inst.pad = findLaunchPad(rocket)
	inst.fx:spawnP2(rocket)
	-- 引擎声
	inst.sound = makeEngineSound(rocket)

	return inst
end

-- ==================== 逐帧驱动 ====================
-- 与服务端同源的解析公式：只用于算「喷量/音量」输入，不移动火箭（火箭由服务端物理驱动）
local function computeSpeedHeight(params, t)
	local fuelTime = params.fuelTime or 1
	local vMax = params.vMax or 0
	-- B方案：对称分段减速（与 Server_Flight/Server_Ambient 同源；参数由 broadcastVisual 广播）
	local GATE = params.gateSpeed
	if vMax > GATE then
		local a = params.accelExponent or 3
		local d = params.decelExponent or 1.2
		local c = params.decelTimeCoeff or 1
		local pa = params.accelHighRatio
		local pd = params.decelHighRatio
		local kv = vMax - GATE
		-- v4.1：与 Server_Flight/Server_Ambient 同源的 sv 平滑（余量 0~2 km/s 内高速段从 0 长出）
		local sv = 1
		if kv < 2 then
			local x = math.clamp(kv / 2, 0, 1)
			sv = x * x * (3 - 2 * x)
		end
		local t0 = (1 - pa * sv) * fuelTime
		local tauHa = pa * fuelTime * sv
		local Tdec = c * fuelTime
		local tauHd = Tdec * pd * sv
		local tauL = Tdec - tauHd
		local HaccLow = GATE * t0 / (a + 1)
		local HT = HaccLow + tauHa * (GATE + kv / 2)
		local HdecHigh = tauHd * (vMax - kv / 2)
		if t <= t0 then
			local q = math.clamp(t / math.max(t0, 1e-6), 0, 1)
			return GATE * (q ^ a), HaccLow * (q ^ (a + 1))
		elseif t <= fuelTime then
			local u = math.clamp((t - t0) / math.max(tauHa, 1e-6), 0, 1)
			local v = GATE + kv * u
			local h = HaccLow + tauHa * (GATE * u + kv * u * u / 2)
			return v, h
		else
			local tt = t - fuelTime
			if tt <= tauHd then
				local u = math.clamp(tt / math.max(tauHd, 1e-6), 0, 1)
				local v = vMax - kv * u
				local h = HT + vMax * tt - kv * tauHd * u * u / 2
				return v, h
			elseif tt < Tdec then
				local q2 = math.clamp((tt - tauHd) / math.max(tauL, 1e-6), 0, 1)
				local v = GATE * ((1 - q2) ^ d)
				local h = HT + HdecHigh + tauL * GATE * (1 - (1 - q2) ^ (d + 1)) / (d + 1)
				return v, h
			else
				return 0, HT + HdecHigh + tauL * GATE / (d + 1)
			end
		end
	end
	-- 退化：vMax≤GATE 走旧两段（低等级机器人）
	local heightTotal = params.heightTotal or 0
	local aExp = params.accelExponent or 3
	local dExp = params.decelExponent or 1.2
	local dCoeff = params.decelTimeCoeff or 1
	local accelWeight = params.accelWeight or 0.6
	if t <= fuelTime then
		local p = math.clamp(t / fuelTime, 0, 1)
		return vMax * (p ^ aExp), heightTotal * (accelWeight * (p ^ (aExp + 1)))
	end
	local q = math.clamp((t - fuelTime) / (fuelTime * dCoeff), 0, 1)
	local v = vMax * ((1 - q) ^ dExp)
	local h = heightTotal * (accelWeight + (1 - (1 - q) ^ (dExp + 1)) * (1 - accelWeight))
	return v, h
end

local function driveIgnite(inst, dt)
	local lockH = inst.params and inst.params.inputLockH or 6
	-- 特效：与玩家点火阶段同款（小火苗渐显 + 台面铺雾），由同一套 step 驱动
	inst.fx:drive(dt, {
		flying = false,
		igniting = true,
		fuelLeft = 1,
		heightStuds = 0,
		radiusRatio = 0,
		inputLock = lockH,
		level = inst.level,
		fxScale = inst.fxScale,
		allStages = true,
	})
	-- 音量跟随「离开发射台的程度」（和镜头震动同一条曲线，只是范围更大）
	if inst.sound then
		inst.sound.Volume = VOLUME.engineIdle * padSoundFactor(inst.rocket, inst.pad)
	end
	-- 站在点火中的火箭旁边：震动（发射台范围内才有，台外没有）
	if Shake and not localPlayerFlying() then
		local f = padShakeFactor(inst.rocket, inst.pad, lockH)
		if f > 0 then Shake.sustain(0.4 * f, 0.2) end
	end
end

local function driveFlying(inst, dt)
	local params = inst.params
	local t = os.clock() - inst.launchAt
	local v, h = computeSpeedHeight(params, t)
	local sp = math.clamp(v / math.max(params.vMax or 1, 0.01), 0, 1)
	local heightStuds = h * (params.scale or 100)
	local fuelLeft = (params.fuelTime or 0) - t
	local lockH = math.max(params.inputLockH or 6, 1)

	-- 特效：同一套 step 驱动（飞行火焰按高度涨、燃料耗尽停喷、气流按速度比例渐强、P2 升墙）
	inst.fx:drive(dt, {
		flying = true,
		igniting = false,
		fuelLeft = fuelLeft,
		heightStuds = heightStuds,
		radiusRatio = sp,	-- 机器人用速度比例近似外扩半径（保持现状行为）
		inputLock = lockH,
		level = inst.level,
		fxScale = inst.fxScale,
		allStages = true,
	})

	-- 引擎声随速度（带音量下限：起飞瞬间速度为 0，不加下限就听不到起飞声）再乘离台程度
	if inst.sound then
		local near = padSoundFactor(inst.rocket, inst.pad)
		inst.sound.Volume = VOLUME.engine * math.max(VOLUME.engineFloor, sp) * near
	end

	-- 玩家站在正在起飞的火箭旁边 → 镜头震动；升到 inputLockH 后台面震动立即停止
	if Shake and not localPlayerFlying() then
		local f = padShakeFactor(inst.rocket, inst.pad, lockH)
		if f > 0 then Shake.sustain(0.62 * f, 0.2) end
	end
end

RunService.Heartbeat:Connect(function(dt)
	for rocket, inst in pairs(instances) do
		if not rocket.Parent then
			destroyInstance(inst)
			instances[rocket] = nil
		else
			local ok, err = pcall(function()
				if inst.phase == "flying" then
					driveFlying(inst, dt)
				else
					driveIgnite(inst, dt)
				end
			end)
			if not ok then
				-- 单帧异常不拖垮其它火箭
				warn("[RocketAmbientFX] 驱动异常：" .. tostring(err))
			end
		end
	end
end)

-- ==================== 事件 ====================
RocketVisualEvent.OnClientEvent:Connect(function(data)
	if not data or not data.kind then return end
	local kind = data.kind
	local rocket = data.rocket
	if not rocket then return end

	if kind == "ambient_ignite" then
		buildInstance(rocket, data)
	elseif kind == "ambient_launch" then
		local inst = instances[rocket]
		if not inst then
			-- ignite 丢失（中途加入/事件顺序异常）：补建，直接进飞行档
			inst = buildInstance(rocket, data)
		end
		if inst then
			inst.params = data
			inst.level = data.level or inst.level
			inst.phase = "flying"
			inst.launchAt = os.clock()
			-- 起飞瞬间：玩家站在发射台范围内才补一次震动（之后靠 driveFlying 的持续震动）
			if Shake and not localPlayerFlying() then
				local f = padShakeFactor(rocket, inst.pad or findLaunchPad(rocket), data.inputLockH or 6)
				if f > 0 then Shake.add(0.55 * f) end
			end
			-- 起飞瞬间直接满火（与玩家 flying_start 一致：点火阶段已经涨过了）；下一帧 drive 接管
			inst.fx.st.flying = true
			inst.fx.st.flameP = 1
			inst.fx.st.flameApplied = -1
		end
	elseif kind == "ambient_end" then
		local inst = instances[rocket]
		if inst then
			destroyInstance(inst)
			instances[rocket] = nil
		end
	end
end)

-- ==================== 非激活机器人火箭一律关粒子 ====================
-- 模板 Enabled=true，克隆到场景会一直喷火/喷气流；只有 instances 里正在点火的火箭
-- 由 driveIgnite/driveFlying 驱动。与玩家 Client_FX 的 muteOthers 对应（FX_Active 跳过）。
local function isRocketModel(c)
	if not c or not c:IsA("Model") then return false end
	local n = c.Name
	return string.find(n, "Rocket") ~= nil or string.find(n, "rocket") ~= nil
end

local function muteRocket(rocket)
	for _, d in ipairs(rocket:GetDescendants()) do
		if d:IsA("ParticleEmitter") then
			-- 已被 FX 驱动中的粒子（FX_Active）跳过：避免把正在喷火的粒子闪断
			if d:GetAttribute("FX_Active") then continue end
			-- 记下原值再清零：只设 Enabled=false 时已发射的粒子还会飞完 Lifetime（看着像"还在喷"）
			-- 只在 Rate>0 时记原值：否则会把"属性还没同步过来的 0"当成原值写死（火焰永远不亮）
			if d:GetAttribute("FX_OrigRate") == nil and d.Rate > 0 then d:SetAttribute("FX_OrigRate", d.Rate) end
			d.Rate = 0
		end
	end
end

local function muteInactive()
	for _, c in ipairs(workspace:GetChildren()) do
		if isRocketModel(c) and not instances[c] then
			muteRocket(c)
		end
	end
end

-- 新火箭出现（升级换模型 / 场景部署）**立即**关，不等循环——否则部署瞬间模型带着模板默认 Enabled=true 喷 1 秒气流特效
workspace.ChildAdded:Connect(function(c)
	if not isRocketModel(c) then return end
	for _, d in ipairs({ 0, 0.15, 0.4 }) do
		task.delay(d, function()
			if c.Parent and not instances[c] then muteRocket(c) end
		end)
	end
end)

task.spawn(function()
	while true do
		muteInactive()
		task.wait(0.2)
	end
end)

return {}
