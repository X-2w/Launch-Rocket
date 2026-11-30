-- ============================================================
-- launch_rocket_Client_CameraShake.lua  （ModuleScript）  [镜头震动]
-- 放置：StarterPlayer > StarterPlayerScripts（与 Client_UI / Client_FX / Client_Main 同目录）
-- 装配：Client_Main 里 require 一次即可（自己监听广播，无需外部调用）
--
-- 三种震动：
--   ① 自己起飞（NotifyEvent flying_start）：一开始幅度大、频率高，1.5 秒左右衰减到
--      「飞行中的持续微震」并保持平稳，飞行结束停止。
--   ② 撞击（NotifyEvent hit）：小震一下，快速衰减。
--   ③ 旁边有火箭正在起飞（机器人/别人的火箭）：由 Client_AmbientFX 每帧调用 M.sustain()，
--      离得越近越明显，走开就停。
--
-- 实现：BindToRenderStep 排在官方相机之后（Camera 优先级 +1），每帧在相机 CFrame 上叠一个
-- 屏幕空间的位移 + 微滚转。官方相机下一帧会重写 CFrame，所以不会累积漂移。
-- ============================================================
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local NotifyEvent = ReplicatedStorage:FindFirstChild("NotifyEvent")
local RocketVisualEvent = ReplicatedStorage:FindFirstChild("RocketVisualEvent")
-- UI 总线（可选依赖）：拿 boarding 时记录的 followRocket，读它的 VisualScale（升级缩放）
local UI = nil
do
	local m = script.Parent and script.Parent:FindFirstChild("launch_rocket_Client_UI")
	if m then
		local ok, mod = pcall(require, m)
		if ok then UI = mod end
	end
end
-- 玩家火箭的视觉缩放倍率（0.5~1，升级越大越接近 1）；拿不到按 1 处理
local function rocketVisualScale()
	local rk = UI and UI.followRocket
	if not rk then
		-- 兜底：按 OwnerUserId 在 workspace 里找自己的火箭
		local lp = game:GetService("Players").LocalPlayer
		if not lp then return 1 end
		for _, c in ipairs(workspace:GetDescendants()) do
			if c:IsA("Model") and c:GetAttribute("OwnerUserId") == lp.UserId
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
-- 缩放 → 震动倍率：小火箭（0.5）≈1.0，满级（1.0）≈1.35（越大越震）
local function scaleToMult(s)
	return 0.65 + 0.7 * math.clamp(s or 1, 0.3, 2)
end
-- v55：参数已抽到 ServerScriptService 的 launch_rocket_Config（Config.cameraShake），
-- 经 flying_start 广播下发覆盖本表；本表仅作兜底默认值，实际调参改 Config。
local CFG = {
	maxOffset = 2.6,        -- 最大位移（studs，trauma=1 时）
	maxRoll = 1.4,          -- 最大滚转（度）
	decay = 0.55,           -- trauma 每秒衰减
	launchTrauma = 0.72,    -- 自己起飞瞬间的基础震动强度（再乘火箭缩放倍率 1.0~1.35）
	hitTrauma = 0.62,       -- v41：撞击强度（旧 0.32 太弱，乘平方后位移只有 0.26 studs，根本看不出来）
	turbTrauma = 0.4,       -- v56：单次撞云强度下调（0.6→0.4），弱起步、连撞叠加
	flightBaseline = 0.16,  -- 飞行中的持续微震（不会完全静下来）
	turbulence = {          -- 撞云颠簸专项（兜底值，与 Config.cameraShake.turbulence 一致）
		pushInit = 0.8,      -- v56：单次撞云横向平移初始强度下调（0.8，连撞叠加上限 2.4）
		pushMax = 2.4,       -- 连撞叠加上限
		pushDur = 1.0,       -- v54：颠簸持续时长（秒），连撞刷新倒计时
		rollOff = true,      -- v54：颠簸期间关闭镜头滚转（倾斜只跟玩家左右输入）
	},
}
local trauma = 0          -- 一次性震动（随时间衰减到 flightBaseline）
local sustain = 0         -- 持续震动（Client_AmbientFX 每帧刷新，超时自动清零）
local sustainUntil = 0
local flightActive = false
local tclock = 0
local turbDir = 1          -- v53：撞云随机左右方向（+1 右 / -1 左）
local pushLateral = 0      -- v53：撞云瞬间横向平移强度（衰减中）
local pushUntil = 0        -- v53：横向平移截止时间
local turbRollOff = false  -- v54：撞云颠簸期间关闭镜头滚转（倾斜必须绑定左右移动，不能无输入乱倾）
local M = {}
-- 叠加一次性震动（取较大值，不累加到爆炸）
function M.add(amount)
	if not amount or amount <= 0 then return end
	trauma = math.min(1, math.max(trauma, amount))
end
-- 持续震动（每帧调用；dur 秒内没再调用就自动清零）
function M.sustain(amount, dur)
	if not amount or amount <= 0 then return end
	if os.clock() > sustainUntil or amount > sustain then
		sustain = math.min(1, amount)
	end
	sustainUntil = os.clock() + (dur or 0.2)
end
function M.stop()
	trauma = 0
	sustain = 0
	sustainUntil = 0
	flightActive = false
	pushLateral = 0
	pushUntil = 0
	turbRollOff = false
end
-- 优先级 Camera+2：官方相机是 Camera，Client_Flight 的跟随相机是 Camera+1，
-- 震动必须排在它们之后叠加，否则会被下一帧的相机写回覆盖。
RunService:BindToRenderStep("RocketCameraShake", Enum.RenderPriority.Camera.Value + 2, function(dt)
	tclock += dt
	if os.clock() > sustainUntil then sustain = 0 end
	-- 一次性震动衰减：飞行中不会低于基线（保持轻微抖动），落地/结算后归零
	local base = flightActive and CFG.flightBaseline or 0
	if trauma > base then
		trauma = math.max(base, trauma - CFG.decay * dt)
	else
		trauma = base
	end
	local amp = math.max(trauma, sustain)
	if amp <= 0.002 then return end
	local cam = workspace.CurrentCamera
	if not cam then return end
	-- trauma² 让衰减更"软"：起步猛、后面迅速收敛
	local s = amp * amp
	-- v52：镜头抖动**以横向为主**——屏幕横向(X)权重 1.0，纵向(Y)只留 0.3
	-- v53：撞云时镜头整体向随机方向（左/右）平移一段，线性衰减；纯镜头效果，不影响火箭倾角
	-- v54：颠簸持续 1 秒；撞云期间关闭滚转（roll），倾斜只由玩家左右输入产生
	local push = 0
	if pushUntil > 0 then
		local remain = pushUntil - os.clock()
		if remain <= 0 then
			pushUntil = 0
			pushLateral = 0
			turbRollOff = false
		else
			push = pushLateral * (remain / ((CFG.turbulence and CFG.turbulence.pushDur) or 1.0))
		end
	end
	local ox = (math.sin(tclock * 27.3) * 0.6 + math.sin(tclock * 41.7 + 1.3) * 0.4) * 1.0 + turbDir * push
	local oy = (math.sin(tclock * 33.1 + 0.7) * 0.6 + math.sin(tclock * 53.9 + 2.1) * 0.4) * 0.3
	local roll = turbRollOff and 0 or (math.sin(tclock * 23.7 + 0.4) * 0.5 + math.sin(tclock * 37.1 + 1.9) * 0.5)
	cam.CFrame = cam.CFrame
		* CFrame.new(ox * CFG.maxOffset * s, oy * CFG.maxOffset * s, 0)
		* CFrame.Angles(0, 0, math.rad(roll * CFG.maxRoll * s))
end)
-- ==================== 事件 ====================
if NotifyEvent then
	NotifyEvent.OnClientEvent:Connect(function(data)
		if not data or not data.type then return end
		local t = data.type
		if t == "flying_start" then
			flightActive = true
			-- v55：镜头参数经 flying_start 广播下发（Config.cameraShake），覆盖本地兜底 CFG
			if data and data.cameraShake then
				local cs = data.cameraShake
				for k, v in pairs(cs) do
					if type(v) == "table" then
						CFG[k] = CFG[k] or {}
						for kk, vv in pairs(v) do CFG[k][kk] = vv end
					else
						CFG[k] = v
					end
				end
			end
			-- 震动强度跟火箭缩放（升级）绑定：火箭越大越震
			-- v11: 起飞不再叠加镜头震动（用户反馈起飞瞬间视角突变观感差）
			-- 保留飞行基线微震与撞击微震
		elseif t == "hit" then
			M.add((data.soft == false) and CFG.hitTrauma or (CFG.hitTrauma * 0.75))
		elseif t == "turbulence" then
			-- v54：撞云镜头抖动——强度弱于起飞（turbTrauma 0.6）；连撞**叠加**强度并刷新 1 秒倒计时；
			-- 随机向左/右平移（不影响火箭本体与倾角）；颠簸期间关闭滚转，倾斜只跟玩家左右输入。
			turbDir = (math.random() > 0.5) and 1 or -1
			local tb = CFG.turbulence or {}
			pushLateral = math.min(tb.pushMax or 2.4, (pushLateral or 0) + (tb.pushInit or 1.2))
			pushUntil = os.clock() + (tb.pushDur or 1.0)
			turbRollOff = (tb.rollOff ~= false)
			trauma = math.min(1, (trauma or 0) + CFG.turbTrauma)
		elseif t == "settle" or t == "deboarded" then
			flightActive = false
		end
	end)
end
if RocketVisualEvent then
	RocketVisualEvent.OnClientEvent:Connect(function(data)
		if data and data.kind == "end" then
			flightActive = false
		end
	end)
end
return M
