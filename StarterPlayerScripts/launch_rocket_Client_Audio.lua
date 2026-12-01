-- ============================================================
-- launch_rocket_Client_Audio.lua  （ModuleScript）  [新增音频模块]
-- 功能：游戏音效与音乐
--   BGM 全程循环（大厅/登机/飞行均播放，飞行中压低音量突出引擎声）
--   按钮点击音（经 UI 模块 M.playClick 调用；未注册时静默跳过）
--   撞击音（NotifyEvent hit 广播，软/硬障碍共用）
--   风声：全程飞行播放（flying_start 启动，音量随速度减弱，飞行结束停止）
--   引擎声：燃料中叠加播放；无燃料停止（统一引擎声，不区分发射段/飞行段）
-- 放置：StarterPlayer > StarterPlayerScripts（与 Client_UI / Client_Flight 同目录）
-- 装配：入口 Client_Main.lua require 本模块（UI 之后、Flight 之前/之后均可）
-- 依赖：RocketVisualEvent（end 事件停止引擎声）/ NotifyEvent（flying_start/hud/hit）
-- 跨模块共享（导出 M）：playClick / startFlightAudio / stopAllAudio / duckBgm / restoreBgm
-- ============================================================

-- ---------- 音效 ID 集中配置（换素材只改这里，服务端/UI 零改动） ----------
local AUDIO = {
	click      = 17208396156,     -- 所有可点击 UI（Roblox GUI Select）
	hit        = 100073950138735, -- 撞击（Consume）
	cloud      = 102316812497046, -- 破云（Tank-Firing）
	fuel       = 15930291180,     -- 吃燃料罐（RobloxRetroSFX08）
	moveTap    = 15675012262,     -- 单击左右（RobloxUIWhoosh04）
	moveHold   = 15675021174,     -- 长按左右（RobloxUILoopAirWhooshes）
	countdown  = 135238015720240, -- 发射倒计时 5→1
	detach     = 97269197502860,  -- 火箭分离（Broken-recovery）
	bgm        = 139992348741850, -- 背景音乐（全程循环）
	engine     = 5199136449,      -- 火箭引擎声（燃料中叠加播放）
	wind       = 107570305797094, -- 风声（全程飞行播放，Wind-Sound）
}

-- 倒计时音频 6.31s、倒计时 5s：从 0 开始播，起飞即停。
-- 如果“5”出现在音频 0.3s 处，就把这里改成 0.3 对齐。
local COUNTDOWN_OFFSET = 0

-- ---------- 音量配置（按素材实测 PlaybackLoudness 归一化：Volume=1 时峰值 → 目标响度） ----------
-- 实测峰值（Volume=1）：bgm 108 / engine 255 / wind 499 / click 44 / hit 131 / cloud 384 / fuel 350 / moveTap 178 / moveHold 115 / countdown 735 / detach 106
local VOLUME = {
	bgm      = 1.00,   -- 2026-12-01：提高 BGM，原来 0.50 被引擎/撞击盖住
	bgmDuck  = 0.45,   -- 飞行中压低（不再压到 0.18 几乎听不见）
	engine   = 2.20,   -- → ~560（循环底噪）
	engineFloor = 0.9, -- 起飞瞬间速度≈0 时的音量下限
	wind     = 0.90,   -- → ~450（×速度比例）
	click    = 4.00,   -- → ~176（素材本身很轻）
	hit      = 9.00,   -- → ~900（再提高，撞击要能压过引擎）
	hitBody  = 4.00,   -- 撞击低频冲击层（撞云素材降速播放，0.5s 截断）
	cloud    = 2.00,   -- → ~768
	fuel     = 1.70,   -- → ~595
	moveTap  = 2.00,   -- → ~356
	moveHold = 2.60,   -- → ~300
	countdown = 1.00,  -- → ~735（本身已大声）
	detach   = 5.20,   -- → ~550（素材很轻）
}

-- ---------- 飞行阈值（服务端 flying_start 广播覆盖） ----------
local vMax = 100   -- 理论最大速度（flying_start 广播覆盖）

-- ============================================================
-- 模块装配
-- ============================================================
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local SoundService = game:GetService("SoundService")
local player = Players.LocalPlayer

local M = {}

-- ---------- 火箭缩放（升级）联动 ----------
-- 引擎声音量跟火箭视觉缩放绑定：小火箭（0.5）≈1.0，满级（1.0）≈1.35
local UI = nil
do
	local m = script.Parent and script.Parent:FindFirstChild("launch_rocket_Client_UI")
	if m then
		local ok, mod = pcall(require, m)
		if ok then UI = mod end
	end
end

local engineMult = 1

local function rocketVisualScale()
	local rk = UI and UI.followRocket
	if not rk and player then
		-- 兜底：按 OwnerUserId 在 workspace 里找自己的火箭
		for _, c in ipairs(workspace:GetDescendants()) do
			if c:IsA("Model") and c:GetAttribute("OwnerUserId") == player.UserId
				and c:GetAttribute("RocketBackground") ~= true then
				rk = c
				break
			end
		end
	end
	if not rk then return 1 end
	local s = rk:GetAttribute("VisualScale")
	return (type(s) == "number" and s > 0) and s or 1
end

local function refreshEngineMult()
	engineMult = 0.65 + 0.7 * math.clamp(rocketVisualScale(), 0.3, 2)
end

-- ---------- Sound 工具 ----------
local function makeSound(id, looped, volume)
	local s = Instance.new("Sound")
	s.SoundId = "rbxassetid://" .. tostring(id)
	s.Looped = looped or false
	s.Volume = volume or 0.5
	s.Parent = SoundService
	return s
end

-- ---------- BGM（全程循环，挂 SoundService 全局可听） ----------
local bgm = makeSound(AUDIO.bgm, false, VOLUME.bgm)
bgm.TimePosition = 8   -- 跳过前 8 秒近乎无声的前奏
bgm:Play()
bgm.Ended:Connect(function()
	bgm.TimePosition = 8
	bgm:Play()
end)

local bgmFlight = false
local bgmPulseUntil = 0
local function bgmBaseVolume()
	return bgmFlight and VOLUME.bgmDuck or VOLUME.bgm
end
local function duckBgm()
	bgmFlight = true
	bgm.Volume = VOLUME.bgmDuck
end
local function restoreBgm()
	bgmFlight = false
	bgm.Volume = VOLUME.bgm
end
-- 新音效出现时短暂压低 BGM，结束后回到当前基准（飞行中 = bgmDuck，平时 = bgm）
local function pulseBgm(level, dur)
	bgm.Volume = level
	bgmPulseUntil = os.clock() + (dur or 0.6)
end
task.spawn(function()
	while true do
		task.wait(0.1)
		if bgmPulseUntil > 0 and os.clock() >= bgmPulseUntil then
			bgmPulseUntil = 0
			bgm.Volume = bgmBaseVolume()
		end
	end
end)

-- ---------- 点击音 ----------
local clickSound = makeSound(AUDIO.click, false, VOLUME.click)
function M.playClick()
	clickSound:Stop()
	clickSound.TimePosition = 0
	clickSound:Play()
end

-- ---------- 声部池：连续撞击重叠，不掐断上一声 ----------
local function makePool(id, vol, n)
	local pool = {}
	for i = 1, n do pool[i] = makeSound(id, false, vol) end
	local idx = 0
	return function()
		idx = idx % #pool + 1
		local s = pool[idx]
		s.TimePosition = 0
		s:Play()
	end
end
-- 撞击 1.93s、命中冷却 0.3s：3 声部轮换，约 0.9s 才会复用第一声
local playHit = makePool(AUDIO.hit, VOLUME.hit, 3)
-- 撞击低频冲击层：撞云素材降速 + 截断 0.5s，补上“撞击感”（单靠 hit 素材很软）
local hitBody = makeSound(AUDIO.cloud, false, VOLUME.hitBody)
if hitBody then hitBody.PlaybackSpeed = 0.70 end
local hitBodyTask = nil
local function playHitBody()
	if not hitBody then return end
	hitBody:Stop()
	hitBody.TimePosition = 0
	hitBody:Play()
	if hitBodyTask then pcall(task.cancel, hitBodyTask) end
	hitBodyTask = task.delay(0.5, function()
		hitBody:Stop()
		hitBodyTask = nil
	end)
end
-- 破云 5.0s：2 声部够用，叠太多会闷
local playCloud = makePool(AUDIO.cloud, VOLUME.cloud, 2)
-- 发射冲击：云素材降速播放，补发射瞬间的低频（玩家和机器人共用）
local launchBurst = makeSound(AUDIO.cloud, false, 2.20)
launchBurst.PlaybackSpeed = 0.80
local function playLaunchBurst()
	launchBurst:Stop()
	launchBurst.TimePosition = 0
	launchBurst:Play()
end

-- ---------- 燃料罐 ----------
local fuelSound = makeSound(AUDIO.fuel, false, VOLUME.fuel)
local function playFuel()
	fuelSound:Stop()
	fuelSound.TimePosition = 0
	fuelSound:Play()
end

-- ---------- 左右移动：单击 whoosh + 长按 loop ----------
local moveTapSound = makeSound(AUDIO.moveTap, false, VOLUME.moveTap)
local moveHoldSound = makeSound(AUDIO.moveHold, true, VOLUME.moveHold)
function M.playMoveTap()
	moveTapSound:Stop()
	moveTapSound.TimePosition = 0
	moveTapSound:Play()
end
function M.startMoveHold()
	if not moveHoldSound.IsPlaying then
		moveHoldSound:Play()
	end
end
function M.stopMoveHold()
	moveHoldSound:Stop()
end

-- ---------- 发射倒计时 ----------
local countdownSound = makeSound(AUDIO.countdown, false, VOLUME.countdown)
function M.startCountdown()
	countdownSound:Stop()
	countdownSound.TimePosition = COUNTDOWN_OFFSET
	countdownSound:Play()
end
function M.stopCountdown()
	countdownSound:Stop()
end

-- ---------- 火箭分离（只放 3 秒） ----------
local detachSound = makeSound(AUDIO.detach, false, VOLUME.detach)
local detachTask = nil
local function playDetach()
	detachSound:Stop()
	detachSound.TimePosition = 0
	detachSound:Play()
	if detachTask then pcall(task.cancel, detachTask) end
	detachTask = task.delay(3, function()
		detachSound:Stop()
		detachTask = nil
	end)
end
local function stopDetach()
	if detachTask then pcall(task.cancel, detachTask); detachTask = nil end
	detachSound:Stop()
end

-- ---------- 无玩家台机器人：3D 引擎声 ----------
local ambientEngines = {}
local function playAmbientEngine(rocket)
	if not rocket or ambientEngines[rocket] then return end
	local part = rocket.PrimaryPart or rocket:FindFirstChildWhichIsA("BasePart")
	if not part then return end
	local s = Instance.new("Sound")
	s.Name = "AmbientEngine"
	s.SoundId = "rbxassetid://" .. tostring(AUDIO.engine)
	s.Looped = true
	s.Volume = 1.80
	s.RollOffMode = Enum.RollOffMode.Inverse
	s.RollOffMinDistance = 40
	s.RollOffMaxDistance = 800
	s.Parent = part
	s:Play()
	ambientEngines[rocket] = s
	-- 起飞瞬间的 3D 冲击层（远处自动衰减）
	local burst = Instance.new("Sound")
	burst.Name = "AmbientLaunchBurst"
	burst.SoundId = "rbxassetid://" .. tostring(AUDIO.cloud)
	burst.Volume = 2.00
	burst.PlaybackSpeed = 0.80
	burst.RollOffMode = Enum.RollOffMode.Inverse
	burst.RollOffMinDistance = 40
	burst.RollOffMaxDistance = 800
	burst.Parent = part
	burst:Play()
	task.delay(5, function() if burst then burst:Destroy() end end)
end
local function stopAmbientEngine(rocket)
	local s = ambientEngines[rocket]
	if s then
		s:Stop()
		s:Destroy()
		ambientEngines[rocket] = nil
	end
end

-- ---------- 飞行音效状态机 ----------
-- 风声：全程飞行播放，音量随速度线性减弱（速度趋近 0 音量趋近 0），飞行结束停止
-- 引擎声：燃料中播放；无燃料停止（不与风声互相替换，二者可叠加）
local engineState = "idle"
local engineLoop = nil   -- 引擎声循环（燃料中播放）
local windLoop = nil     -- 风声循环（全程飞行播放）

local function stopLoop(loop)
	if loop then
		loop:Stop()
		loop:Destroy()
	end
	return nil
end

-- 启动风声（全程飞行）
local function startWind()
	if windLoop then return end
	windLoop = makeSound(AUDIO.wind, true, VOLUME.wind)
	windLoop:Play()
end

local function stopWind()
	windLoop = stopLoop(windLoop)
end

-- 引擎声：燃料中播放
local function startEngine()
	if engineLoop then return end
	engineLoop = makeSound(AUDIO.engine, true, VOLUME.engine * engineMult)
	engineLoop:Play()
end

local function stopEngine()
	engineLoop = stopLoop(engineLoop)
end

local function stopAllFlight()
	stopWind()
	stopEngine()
	M.stopCountdown()
	M.stopMoveHold()
	stopDetach()
	engineState = "idle"
end

-- 飞行中每帧（hud 广播驱动）更新音效
-- 规则（与用户定义一致）：
--   风声全程飞行播放：音量 = windBase × clamp(speed/vMax, 0, 1) 随速度减弱
--   引擎声：fuelLeft > 0 播放，音量 = engineBase × clamp(speed/vMax, 0, 1) 全程随速度缩放；≤ 0 停止
local function updateEngine(data)
	if not data or not data.flying then
		return
	end
	local fuelLeft = data.fuelLeft or 0
	local speed = data.speed or 0
	local ratio = math.clamp(speed / math.max(vMax, 1), 0, 1)

	-- 风声：每帧更新音量（全程）
	if windLoop then
		windLoop.Volume = VOLUME.wind * ratio
	end

	-- 引擎声：燃料判定 + 音量随速度缩放（带下限，起飞瞬间速度≈0 也能听见；再乘火箭缩放倍率）
	if fuelLeft <= 0 then
		stopEngine()
	elseif engineLoop then
		engineLoop.Volume = VOLUME.engine * math.max(VOLUME.engineFloor, ratio) * engineMult
	end
end

-- ---------- 事件绑定 ----------
local function bindEvents()
	-- NotifyEvent：flying_start（起飞，启动风声+引擎声）/ hud（每帧燃料/速度，驱动状态机）/ hit（撞击音）
	local NotifyEvent = ReplicatedStorage:FindFirstChild("NotifyEvent")
	if NotifyEvent then
		NotifyEvent.OnClientEvent:Connect(function(data)
			if not data or not data.type then return end
			local t = data.type
			if t == "flying_start" then
				vMax = data.vMax or vMax
				refreshEngineMult()   -- 按本枚火箭的缩放（升级）算引擎声倍率
				startWind()
				startEngine()
				duckBgm()
				playLaunchBurst()
				pulseBgm(0.50, 1.0)
			elseif t == "hud" then
				updateEngine(data)
			elseif t == "hit" then
				-- 撞击：主声 + 低频冲击层（撞云/硬障碍统一用撞击声，云素材只留给 turbulence）
				playHit()
				playHitBody()
				pulseBgm(0.28, 0.5)
			elseif t == "turbulence" then
				playCloud()   -- 撞云（soft 分派表走 turbulence 事件）
				pulseBgm(0.35, 0.4)
			elseif t == "fueltank" then
				playFuel()
				pulseBgm(0.38, 0.4)
			end
		end)
	else
		warn("[RocketIncremental] NotifyEvent not found: audio 模块跳过事件绑定")
	end

	-- RocketVisualEvent end：飞行结束，停风声/引擎，恢复 BGM（带等待循环，与 Client_Flight 装配时序一致）
	local deadline = os.clock() + 10
	local RocketVisualEvent = nil
	while not RocketVisualEvent and os.clock() < deadline do
		RocketVisualEvent = ReplicatedStorage:FindFirstChild("RocketVisualEvent")
		if not RocketVisualEvent then task.wait(0.5) end
	end
	if RocketVisualEvent then
		RocketVisualEvent.OnClientEvent:Connect(function(data)
			local kind = data and data.kind
			local rocket = data and data.rocket
			if kind == "end" then
				stopAllFlight()
				restoreBgm()
			elseif kind == "stage_detach" then
				playDetach()
				pulseBgm(0.38, 0.8)
			elseif kind == "ambient_launch" then
				playAmbientEngine(rocket)
				pulseBgm(0.50, 0.8)
			elseif kind == "ambient_end" then
				stopAmbientEngine(rocket)
			end
		end)
	else
		warn("[RocketIncremental] 10s 内未找到 RocketVisualEvent：跳过飞行结束音效停止绑定")
	end

	-- 兜底：NotifyEvent deboarded / settle 类型也可触发停止（RocketVisualEvent 已覆盖主要路径）
end

-- ---------- 供其他模块调用 ----------
function M.startFlightAudio()
	startWind()
	startEngine()
	duckBgm()
end

function M.stopAllAudio()
	stopAllFlight()
	restoreBgm()
end

bindEvents()

return M
