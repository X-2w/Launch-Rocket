-- ============================================================
-- launch_rocket_Client_FX —— 火箭特效统一驱动（玩家 + 机器人共用同一套逻辑）
-- 只驱动火箭模型**自带**的粒子（不再自建烟雾/尾焰/光球）
--   ① 引擎火焰（每个引擎下名为 ParticleEmitter）：点火渐显 / 熄火渐隐
--   ② Stage3.dust 下的气流摩擦特效：速度超过临界速度后渐显，回落渐隐
-- 控制量只用 Rate + Size + Enabled，不动 Speed / Transparency / Color。
--
-- v67：重构为 Driver 工厂。机器人侧 launch_rocket_Client_AmbientFX 通过
-- FX.newDriver() 复用同一套 capture / applyFlame / applyDust / P2 台面烟 /
-- cleanup 逻辑。**以后改特效/参数只需改本文件的 CFG**，玩家与机器人同步生效。
-- 玩家侧仍由模块内 player driver + NotifyEvent / UI 轮询驱动（行为不变）。
-- ============================================================
local FX = {}

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Players = game:GetService("Players")
local NotifyEvent = ReplicatedStorage:WaitForChild("NotifyEvent")
local RocketVisualEvent = ReplicatedStorage:FindFirstChild("RocketVisualEvent")

-- ==================== 可调参数（唯一真源：玩家与机器人都读这里） ====================
local CFG = {
	flame = {
		igniteIdle = 0.30,		-- 点火阶段火焰强度（小火苗；1 = 模型原值）
		igniteSeconds = 3.0,	-- 点火从 0 涨到 igniteIdle 的时长（建议 = 倒计时长度）
		fadeSeconds = 0.9,		-- 熄火渐隐时长（秒）
		minSize = 0.25,			-- 强度 0 时的粒子尺寸倍率
		rateMul = 1.0,			-- 满火时的 Rate 倍率（1 = 模型原值）
	},
	-- 火焰飞行阶段按**高度**涨：到 inputLock 高度（能左右移动）时满火
	dust = {
		pow = 1.6,				-- >1：刚外扩时很淡，越靠外越明显
		minSize = 0.5,			-- 强度 0 时的粒子尺寸倍率
		fadeSeconds = 0.35,	-- 强度跟随半径的过渡时长（秒）
		rateMul = 1.0,
	},
	-- P2 台面烟（水平环形，严格 XZ 平面）
	p2 = {
		layerSize = 6.0,
		layerRate = 34,
		layerSpeed = 2.2,
		layerSpread = 120,
		wallSize = 7.5,
		wallRate = 60,
		wallSpeed = 7,
		wallAccel = 6,
		wallSpread = 70,
		innerCount = 6,
		rimCount = 10,
		height = 2.5,
		lifetime = 2.2,
		drag = 1.2,
		rangeMul = 2.6,
		rangeMin = 8,
	},
	igniteRatio = 0.75,
	levelGrow = 0.12,
}
FX.CFG = CFG

local P2_TEXTURE = "rbxassetid://16830673704"

-- ==================== 工具 ====================
local function findAny(root, names, className)
	if not root then return nil end
	for _, n in ipairs(names) do
		local c = root:FindFirstChild(n, true)
		if c and (not className or c:IsA(className)) then return c end
	end
	return nil
end

local function getUiRoot()
	local pg = Players.LocalPlayer and Players.LocalPlayer.PlayerGui
	if not pg then return nil end
	return pg:FindFirstChild("UI", true)
		or pg:FindFirstChild("ScreenGui", true)
		or pg:FindFirstChildOfClass("ScreenGui")
		or pg
end

-- 火箭视觉缩放 → 特效缩放（Scene 部署时写 VisualScale；背景火箭没有按 1）
local function computeFxScale(rocket)
	local s = rocket and rocket:GetAttribute("VisualScale")
	if type(s) == "number" and s > 0 then
		return math.clamp(s, 0.5, 2.5)
	end
	return 1
end
FX.computeFxScale = computeFxScale

-- 发射台外接圆半径（30×30 → 21.2）：烟雾射程的**上限**
local function padCircumRadius(pad)
	local sx = (pad.Size and pad.Size.X) or 30
	local sz = (pad.Size and pad.Size.Z) or 30
	return math.sqrt(sx * sx + sz * sz) * 0.5
end

-- 火箭自身水平半径（包围盒 XZ 半宽）：射程按它算，小火箭就别铺满整个台子
local function rocketHalfWidth(rocket)
	if not rocket then return 6 end
	local ok, _, size = pcall(function() return rocket:GetBoundingBox() end)
	if ok and size then
		return math.max(size.X, size.Z) * 0.5
	end
	return 6
end

-- 找最近的发射台（P2 台面扩散烟挂在它上面）
local function findLaunchPad(rocket)
	local site = workspace:FindFirstChild("LaunchSite")
	if not site or not rocket then return nil end
	local best, bestDist = nil, math.huge
	local rp = rocket.PrimaryPart or rocket:FindFirstChildWhichIsA("BasePart")
	if not rp then return nil end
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

-- vSep2：向上回溯火焰所属的推进级（Name 匹配 ^Stage%d+ 的 Model 祖先）
local function stageIndexOf(inst)
	local p = inst.Parent
	while p do
		local idx = tonumber(string.match(p.Name or "", "^Stage(%d+)$"))
		if idx then return idx end
		p = p.Parent
	end
	return nil
end

-- 原始值缓存：**弱表 key=实例本身**——同一零件下可能挂多个同名发射器
--（Rocket1 的 Booster4.Part 就有 3 个），按路径做 key 会共用第一个的原值。
local origCache = setmetatable({}, { __mode = "k" })

-- ==================== Driver（每枚火箭一份，玩家与机器人通用） ====================
local Driver = {}
Driver.__index = Driver

function Driver.new()
	return setmetatable({
		st = {
			rocket = nil,
			flame = {},
			dust = {},
			p2 = nil,
			pad = nil,
			p2All = {},
			level = 1,
			curStage = 1,
			minStage = 1,
			fxScale = 1,
			flameP = 0,
			flameApplied = -1,
			dustI = 0,
			dustApplied = -1,
			igniting = false,
			flying = false,
			fuelLeft = 1,
			speed = 0,
			vMax = 1,
			scale = 100,
			gateSpeed = 200,
			heightStuds = 0,
			radiusRatio = 0,
			inputLock = 6,
			boardEverSeen = false,
			boardGoneSince = nil,
			launchFired = false,
			countdownLabel = nil,
		},
	}, Driver)
end

-- 采集火箭模型自带的粒子（玩家与机器人同机制）：
--   dust 子级（大小写不敏感） = 气流摩擦特效
--   其余所有 ParticleEmitter = 引擎火焰（SmokePart 等辅助烟也归火焰）
function Driver:capture(rocket)
	local st = self.st
	st.flame = {}
	st.dust = {}
	st.minStage = nil
	for _, d in ipairs(rocket:GetDescendants()) do
		if d:IsA("ParticleEmitter") then
			local o = origCache[d]
			-- 服务端部署时已把粒子关掉（Rate=0）并记下原值，这里必须读属性，否则拿到 0 → 火焰永不亮
			local origRate = d:GetAttribute("FX_OrigRate")
			if origRate == nil then origRate = d.Rate end
			if not o then
				o = { rate = origRate, size = d.Size.Keypoints, speed = { d.Speed.Min, d.Speed.Max }, life = { d.Lifetime.Min, d.Lifetime.Max } }
				origCache[d] = o
			elseif (o.rate or 0) <= 0 and origRate > 0 then
				-- 上次读到 0（属性还没复制过来），补正成真实原值
				o.rate = origRate
			end
			local rec = { pe = d, rate = o.rate, size = o.size, speed = o.speed, life = o.life, stageIdx = stageIndexOf(d) }
			local pname = d.Parent and string.lower(d.Parent.Name) or ""
			if pname == "dust" then
				st.dust[#st.dust + 1] = rec
			else
				st.flame[#st.flame + 1] = rec
				if rec.stageIdx and (not st.minStage or rec.stageIdx < st.minStage) then
					st.minStage = rec.stageIdx
				end
			end
		end
	end
end

-- Size 是 NumberSequence（不可 tween），按倍率重建关键帧
local function scaleSize(pe, kps, k)
	local out = {}
	for i, kp in ipairs(kps) do
		out[i] = NumberSequenceKeypoint.new(kp.Time, kp.Value * k, kp.Envelope)
	end
	pe.Size = NumberSequence.new(out)
end

-- i = 强度 0..1：Rate 线性、Size 从 minSize 长到 1、Enabled 作总开关
function Driver:applyList(list, i, minSize)
	local on = i > 0.02
	-- Speed/Lifetime 也跟着强度缩：低强度 = 飞得慢 + 消失快 → 火焰短小；只缩 Size 会变成又细又长
	local k = 0.35 + 0.65 * i
	local ks = minSize + (1 - minSize) * i
	for _, rec in ipairs(list) do
		local pe = rec.pe
		if pe and pe.Parent then
			if pe.Enabled ~= on then pe.Enabled = on end
			pe.Rate = rec.rate * i
			pe:SetAttribute("FX_Active", true)	-- 标记激活中，muteOthers/muteInactive 跳过（避免交叉静音）
			scaleSize(pe, rec.size, ks)
			if rec.speed then pe.Speed = NumberRange.new(rec.speed[1] * k, rec.speed[2] * k) end
			if rec.life then pe.Lifetime = NumberRange.new(rec.life[1] * k, rec.life[2] * k) end
		end
	end
end

-- vSep2：火焰只驱动当前推进级（curStage）；allStages=true 时驱动全部（机器人侧无分离广播，保持全部喷火）
function Driver:applyFlame(i, allStages)
	local st = self.st
	local cur = st.curStage or 1
	-- 非当前级的火焰先关掉（allStages 时不关）
	if not allStages then
		for _, rec in ipairs(st.flame) do
			local pe = rec.pe
			if pe and pe.Parent and rec.stageIdx ~= cur and pe.Enabled then
				pe.Enabled = false
			end
		end
	end
	local list = {}
	for _, rec in ipairs(st.flame) do
		if allStages or rec.stageIdx == cur then
			list[#list + 1] = rec
		end
	end
	self:applyList(list, i, CFG.flame.minSize)
end

function Driver:applyDust(i)
	self:applyList(self.st.dust, i, CFG.dust.minSize)
end

-- 强度向目标靠拢（上升用 upRate，下降用 downRate，单位 1/s）
local function approach(cur, target, upRate, downRate, dt)
	if target > cur then return math.min(target, cur + upRate * dt) end
	return math.max(target, cur - downRate * dt)
end

-- ==================== P2 台面烟（每 driver 自建自删，互不干扰） ====================
function Driver:destroyP2()
	local st = self.st
	if st.p2All then
		for _, pe in ipairs(st.p2All) do
			if pe and pe.Parent then
				local att = pe.Parent
				if att then att:Destroy() end
			end
		end
	end
	st.p2All = {}
	st.p2 = nil
	st.pad = nil
end

-- 台面雾场：中心 + 内圈 + 外圈，每个都是一个小发射器，叠起来才是"铺满台面的一层雾"
function Driver:makePadSmoke(rocket, pad)
	if not pad then return nil end
	local st = self.st
	local cfg = CFG.p2
	local padTop = pad.Size and (pad.Size.Y * 0.5) or 0.5
	local maxR = padCircumRadius(pad)
	local range = math.clamp(rocketHalfWidth(rocket) * cfg.rangeMul, cfg.rangeMin, maxR)
	local y = padTop + cfg.height
	local out = { center = nil, inner = {}, rim = {}, range = range }
	local function makePuff(cf)
		local attach = Instance.new("Attachment")
		attach.Name = "FX_P2_Attach"
		attach.CFrame = cf
		attach.Parent = pad
		local pe = Instance.new("ParticleEmitter")
		pe.Name = "FX_P2_Emitter"
		pe.Texture = P2_TEXTURE
		pe.EmissionDirection = Enum.NormalId.Top
		pe.SpreadAngle = Vector2.new(cfg.layerSpread, cfg.layerSpread)
		pe.Speed = NumberRange.new(cfg.layerSpeed)
		pe.Rate = 0
		pe.Lifetime = NumberRange.new(cfg.lifetime)
		pe.Size = NumberSequence.new(cfg.layerSize * 0.6, cfg.layerSize)
		pe.Drag = cfg.drag
		pe.Acceleration = Vector3.zero
		pe.Transparency = NumberSequence.new(0.35, 1)
		pe.Color = ColorSequence.new(Color3.fromRGB(200, 200, 210))
		pe.LightInfluence = 0.35
		pe.ZOffset = 1
		pe.Enabled = false
		pe.Parent = attach
		st.p2All[#st.p2All + 1] = pe
		return pe
	end
	out.center = makePuff(CFrame.new(0, y, 0))
	for i = 1, cfg.innerCount do
		local ang = (i - 1) / cfg.innerCount * math.pi * 2
		local r = range * 0.5
		out.inner[#out.inner + 1] = makePuff(CFrame.new(math.cos(ang) * r, y, math.sin(ang) * r))
	end
	for i = 1, cfg.rimCount do
		local ang = (i - 1) / cfg.rimCount * math.pi * 2
		out.rim[#out.rim + 1] = makePuff(CFrame.new(math.cos(ang) * range, y, math.sin(ang) * range))
	end
	return out
end

function Driver:spawnP2(rocket)
	self:destroyP2()
	local pad = findLaunchPad(rocket)
	self.st.pad = pad
	local p2 = self:makePadSmoke(rocket, pad)
	self.st.p2 = p2
end

-- 每帧驱动：点火 = 台面铺雾；飞行 = 外圈升墙；空闲 = 全关
function Driver:applyP2()
	local st = self.st
	local p2 = st.p2
	if not p2 or not p2.center then return end
	local cfg = CFG.p2
	local lv = 1 + math.max((st.level or 1) - 1, 0) * CFG.levelGrow
	local fs = st.fxScale or 1
	local function setAll(rate, speed, accel, spread, sizeSeq)
		local on = rate > 0.01
		local all = { p2.center }
		for _, pe in ipairs(p2.inner) do all[#all + 1] = pe end
		for _, pe in ipairs(p2.rim) do all[#all + 1] = pe end
		for _, pe in ipairs(all) do
			if pe and pe.Parent then
				if pe.Enabled ~= on then pe.Enabled = on end
				pe.Rate = rate
				pe.Speed = NumberRange.new(speed)
				pe.Acceleration = accel
				pe.SpreadAngle = Vector2.new(spread, spread)
				pe.Size = sizeSeq
			end
		end
	end

	if st.flying then
		-- 起飞：中心/内圈关掉（引擎把正下方吹散），外圈加速上升 → 中间低边缘高
		if p2.center.Parent then p2.center.Rate = 0; p2.center.Enabled = false end
		for _, pe in ipairs(p2.inner) do if pe.Parent then pe.Rate = 0; pe.Enabled = false end end
		local h0 = math.max(st.inputLock or 6, 1)
		local fade = math.clamp(1 - (st.heightStuds or 0) / (h0 * 3), 0, 1)
		local wsz = cfg.wallSize * lv * fs
		local wseq = NumberSequence.new(wsz * 0.7, wsz)
		local wrate = cfg.wallRate * lv * fade
		for _, pe in ipairs(p2.rim) do
			if pe.Parent then
				local on = wrate > 0.01
				if pe.Enabled ~= on then pe.Enabled = on end
				pe.Speed = NumberRange.new(cfg.wallSpeed)
				pe.Acceleration = Vector3.new(0, cfg.wallAccel, 0)
				pe.SpreadAngle = Vector2.new(cfg.wallSpread, cfg.wallSpread)
				pe.Size = wseq
				pe.Rate = wrate
			end
		end
	elseif st.igniting then
		-- 点火：全部低速宽扩散 → 台面铺一层雾
		local base = cfg.layerSize * lv * fs
		setAll(cfg.layerRate * lv * CFG.igniteRatio, cfg.layerSpeed, Vector3.zero, cfg.layerSpread, NumberSequence.new(base * 0.6, base))
	else
		local base = cfg.layerSize * lv * fs
		setAll(0, cfg.layerSpeed, Vector3.zero, cfg.layerSpread, NumberSequence.new(base * 0.6, base))
	end
end

-- ==================== 每帧驱动（同一套：玩家 step / 机器人 drive→step） ====================
function Driver:step(dt, allStages)
	local st = self.st
	-- 火焰目标强度：燃料耗尽停喷；飞行按高度涨到满火；点火保持小火苗
	local target = 0
	if (st.fuelLeft or 0) > 0 then
		if st.flying then
			local lockH = math.max(st.inputLock or 6, 1)
			local hR = math.clamp((st.heightStuds or 0) / lockH, 0, 1)
			target = CFG.flame.igniteIdle + (1 - CFG.flame.igniteIdle) * hR
		elseif st.igniting then
			target = CFG.flame.igniteIdle
		end
	end
	if st.flying then
		st.flameP = target
	else
		local up = 1 / math.max(CFG.flame.igniteSeconds, 0.05)
		local dn = 1 / math.max(CFG.flame.fadeSeconds, 0.05)
		st.flameP = approach(st.flameP, target, up, dn, dt)
	end
	local fi = st.flameP * CFG.flame.rateMul
	if math.abs(fi - st.flameApplied) > 0.004 then
		self:applyFlame(fi, allStages)
		st.flameApplied = fi
	end

	-- 气流：速度过临界立即渐显（不再等外扩半径慢慢爬），外加外扩比例
	local dTarget = 0
	if st.flying then
		local rr = math.clamp(st.radiusRatio or 0, 0, 1)
		local vGate = st.gateSpeed or 200
		local vTop = math.max((st.vMax or 1) * (st.scale or 50), vGate + 1)
		local sp = math.clamp(((st.speed or 0) - vGate) / (vTop - vGate), 0, 1)
		dTarget = math.max(rr, sp) ^ CFG.dust.pow * CFG.dust.rateMul
	end
	local dr = 1 / math.max(CFG.dust.fadeSeconds, 0.05)
	st.dustI = approach(st.dustI, dTarget, dr, dr, dt)
	if math.abs(st.dustI - st.dustApplied) > 0.004 then
		self:applyDust(st.dustI)
		st.dustApplied = st.dustI
	end
	self:applyP2()
end

-- 外部驱动入口（机器人侧每帧调用）：把输入写进 st 再走同一套 step
function Driver:drive(dt, ctx)
	ctx = ctx or {}
	local st = self.st
	st.flying = ctx.flying or false
	st.igniting = ctx.igniting or false
	st.fuelLeft = ctx.fuelLeft
	if st.fuelLeft == nil then st.fuelLeft = 0 end
	st.heightStuds = ctx.heightStuds or 0
	st.radiusRatio = ctx.radiusRatio or 0
	st.inputLock = ctx.inputLock or 6
	if ctx.level then st.level = ctx.level end
	if ctx.fxScale then st.fxScale = ctx.fxScale end
	self:step(dt, ctx.allStages)
end

-- ==================== 清理（幂等） ====================
function Driver:cleanup()
	local st = self.st
	for _, list in ipairs({ st.flame, st.dust }) do
		for _, rec in ipairs(list) do
			local pe = rec.pe
			if pe and pe.Parent then
				pe.Enabled = false
				pe.Rate = 0
				pe:SetAttribute("FX_Active", nil)	-- 释放激活标记，muteOthers/muteInactive 可重新接管
				scaleSize(pe, rec.size, 1)	-- 尺寸还原，下次 capture 才是原值
				if rec.speed then pe.Speed = NumberRange.new(rec.speed[1], rec.speed[2]) end
				if rec.life then pe.Lifetime = NumberRange.new(rec.life[1], rec.life[2]) end
			end
		end
	end
	st.flameP = 0
	st.flameApplied = -1
	st.dustI = 0
	st.dustApplied = -1
	st.flying = false
	st.igniting = false
	st.launchFired = false
	st.boardEverSeen = false
	st.boardGoneSince = nil
end

-- 真正清空（下飞机/登机界面消失时用）：连引用一起丢掉
function Driver:fullReset()
	self:destroyP2()
	self:cleanup()
	local st = self.st
	st.rocket = nil
	st.flame = {}
	st.dust = {}
	st.curStage = 1
	st.minStage = 1
	st.boardEverSeen = false
	st.boardGoneSince = nil
end

FX.newDriver = Driver.new

-- ==================== 玩家侧装配（单例 player driver） ====================
local player = FX.newDriver()
local st = player.st

local pollConn = nil
local gen = 0

local function findCountdown()
	if st.countdownLabel and st.countdownLabel.Parent then return st.countdownLabel end
	st.countdownLabel = nil
	local root = getUiRoot()
	if not root then return nil end
	st.countdownLabel = findAny(root, { "CountdownLabel", "Countdown", "倒计时" }, "TextLabel")
		or findAny(root, { "CountdownLabel", "Countdown", "倒计时" })
	return st.countdownLabel
end

-- 点火轮询 / 下飞机兜底
local function startPoll()
	if pollConn then return end
	pollConn = RunService.Heartbeat:Connect(function()
		if not st.rocket then return end
		local cd = findCountdown()
		local cdIgniting = cd and cd.Visible
		local attrIgniting = false
		do
			local pg = Players.LocalPlayer and Players.LocalPlayer.PlayerGui
			if pg then attrIgniting = (pg:GetAttribute("RocketIgniting") == true) end
		end
		local nowIgniting = st.launchFired or cdIgniting or attrIgniting
		if nowIgniting ~= st.igniting then
			st.igniting = nowIgniting
			if not nowIgniting then st.launchFired = false end
		end
		-- 下飞机兜底：登机界面消失 1s 且未点火 → 清理
		if not st.flying then
			local root = getUiRoot()
			local boarding = root and findAny(root, { "BoardingFrame", "Boarding", "BoardFrame", "登机Frame", "登机" })
			if boarding and boarding.Visible then
				st.boardEverSeen = true
				st.boardGoneSince = nil
			elseif st.boardEverSeen and not (attrIgniting or cdIgniting) then
				st.boardGoneSince = st.boardGoneSince or os.clock()
				if os.clock() - st.boardGoneSince > 1.0 then
					player:fullReset()
					if pollConn then pollConn:Disconnect(); pollConn = nil end
				end
			else
				st.boardGoneSince = nil
			end
		end
	end)
end

local function buildFX(rocket)
	player:fullReset()
	if not rocket then return end
	gen = gen + 1
	st.rocket = rocket
	st.flying = false
	st.fuelLeft = 1
	player:capture(rocket)
	st.curStage = st.minStage or 1
	player:applyFlame(0)
	player:applyDust(0)
	st.fxScale = computeFxScale(rocket)
	player:spawnP2(rocket)
	st.flameApplied = 0
	st.dustApplied = 0
	-- 火箭刚复制过来时子级可能还没到齐，延迟再采一次；capture 从缓存取原值，重采不会丢原参数。
	task.delay(0.4, function()
		if st.rocket == rocket then
			player:capture(rocket)
			st.fxScale = computeFxScale(rocket)
			player:spawnP2(rocket)
			st.flameApplied = -1
			st.dustApplied = -1
		end
	end)
	startPoll()
end

-- ==================== 事件 ====================
NotifyEvent.OnClientEvent:Connect(function(data)
	if not data or not data.type then return end
	local t = data.type

	if t == "boarding" then
		if not data.rocket then return end
		buildFX(data.rocket)

	elseif t == "flying_start" then
		st.flying = true
		st.vMax = data.vMax or 1
		st.scale = data.scaleStudsPerKm or 100
		st.gateSpeed = data.gateSpeed or 200
		st.fuelLeft = 1
		st.igniting = true
		st.flameP = 1	-- 起飞瞬间直接满火（点火阶段已经涨过了）

	elseif t == "hud" then
		if st.rocket and st.flying then	-- 飞行结束后的残留 hud 不再回拉火焰
			if data.speed then st.speed = data.speed end
			if data.fuelLeft then st.fuelLeft = data.fuelLeft end
			if data.heightStuds then st.heightStuds = data.heightStuds end
			if data.radiusRatio then st.radiusRatio = data.radiusRatio end
			if data.level then st.level = data.level end
		end

	elseif t == "settle" or t == "deboarded" then
		-- 结算/离机后断开点火轮询：否则 UI 里残留的倒计时标签会让 igniting 重新变 true，火焰又亮起来
		if pollConn then pollConn:Disconnect(); pollConn = nil end
		st.flying = false
		st.igniting = false
		st.fuelLeft = 0
		local myGen = gen
		task.delay(math.max(CFG.flame.fadeSeconds, 0.2) + 0.15, function()
			if gen == myGen then player:cleanup() end
		end)
	end
end)

-- 飞行结束兜底（死亡/手动脱离等路径）
if RocketVisualEvent then
	RocketVisualEvent.OnClientEvent:Connect(function(data)
		if data and data.kind == "end" then
			st.flying = false
			st.igniting = false
			st.fuelLeft = 0
			local myGen = gen
			task.delay(math.max(CFG.flame.fadeSeconds, 0.2) + 0.15, function()
				if gen == myGen then player:cleanup() end
			end)
		elseif data and data.kind == "stage_detach" then
			-- vSep2：分离掉 StageN 后，当前推进级切到 N+1（只有它在喷火）
			local n = data.stage and tonumber(string.match(data.stage.Name or "", "^Stage(%d+)$"))
			if n then
				st.curStage = n + 1
				-- v66：分离瞬间强度没变也要强制重算火焰归属，否则旧级火焰跟分离体走、新级从不点亮
				local fiNow = st.flameP * CFG.flame.rateMul
				player:applyFlame(fiNow)
				st.flameApplied = fiNow
			end
		end
	end)
end

-- ==================== 主循环 ====================
RunService.Heartbeat:Connect(function(dt)
	if not st.rocket then return end
	player:step(dt)
end)

-- ==================== 非飞行火箭一律关粒子 ====================
-- 模板 Enabled=true，克隆到场景会一直喷火/喷气流；只有被驱动的火箭（玩家 st.rocket /
-- AmbientFX 的 instances）会由 step 接管。机器人 driver 驱动的粒子带 FX_Active，跳过。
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
			if d:GetAttribute("FX_OrigRate") == nil and d.Rate > 0 then d:SetAttribute("FX_OrigRate", d.Rate) end
			d.Rate = 0
		end
	end
end

local function muteOthers()
	for _, c in ipairs(workspace:GetChildren()) do
		if c ~= st.rocket and isRocketModel(c) then
			muteRocket(c)
		end
	end
end

-- 新火箭出现（升级换模型 / 场景部署）**立即**关，不等循环——否则部署瞬间模型带着模板默认 Enabled=true 喷 1 秒气流特效
workspace.ChildAdded:Connect(function(c)
	if not isRocketModel(c) then return end
	for _, d in ipairs({ 0, 0.15, 0.4 }) do
		task.delay(d, function()
			if c ~= st.rocket and c.Parent then muteRocket(c) end
		end)
	end
end)

task.spawn(function()
	while true do
		muteOthers()
		task.wait(0.2)
	end
end)

return FX
