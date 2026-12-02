local DEBUG_FLIGHT = false
local _rawPrint, _rawWarn = print, warn
local function fprint(...) if DEBUG_FLIGHT then _rawPrint(...) end end
local function fwarn(...) if DEBUG_FLIGHT then _rawWarn(...) end end
-- ============================================================
-- launch_rocket_Server_Flight.lua  （Script）  [拆分自 launch_rocket_Core.lua]
-- 功能模块：飞行（服务端权威）
--   数值计算（推力/燃料/理论高度）/ 飞行平滑物理（锚定与碰撞一次性初始化）/
--   手动障碍检测（Obstacles 文件夹 Soft_/Hard_/Field_/Cloud_ AABB）/ 云朵护体 /
--   飞行启动 / 推进循环（Heartbeat：角度控制/障碍命中/零速结算/实时到账/HUD 广播）/
--   飞行收尾（结算 / 归位 / 角色恢复）/ 事件绑定（LaunchEvent / StopEvent /
--   DeboardEvent / MoveEvent）
-- 放置：ServerScriptService（与 Config.lua / Server_Data.lua / Server_Scene.lua 同目录）
-- 装配：入口脚本按顺序 require：Config -> Server_Data -> Server_Scene -> Server_Flight
-- 依赖：require Server_Data 获取 M（跨模块共享总线），并把自己的导出符号注册到 M
-- 跨模块共享（全局 + M 注册）：engageRocketPhysics / disengageRocketPhysics
-- 跨模块调用（从 M 读取）：LaunchEvent / StopEvent / DeboardEvent / MoveEvent /
--   NotifyEvent / RocketVisualEvent / profiles / getProfile / setRocketState /
--   resetRocketToHome / setRocketPromptEnabled / setSeatInteractable /
--   restoreCharacter / teleportPlayerToDefault / refreshHallRockets /
--   launchSiteEnabled / respawnPos
-- ============================================================
-- ==================== 模块导出表（跨模块共享总线，与 Server_Data 同源） ====================
-- v36：诊断日志总开关（排查时改 true；平时关掉避免控制台刷屏）
local DIAG_LOG = false
local function dfprint(...)
	if DIAG_LOG then fprint(...) end
end
local function dfwarn(...)
	if DIAG_LOG then fwarn(...) end
end
local M = require(script.Parent.launch_rocket_Server_Data)   -- 拿到数据模块导出表（RemoteEvent / profiles / getProfile / ...）
local Config = require(script.Parent.launch_rocket_Config)
local Analytics = require(script.Parent.launch_rocket_Server_Analytics)
local TerrainGen = require(game:GetService("ReplicatedStorage"):WaitForChild("launch_rocket_TerrainGen"))
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
-- 全局 RemoteEvent 由 Server_Data 创建：LaunchEvent / BuyEvent / MoveEvent / StopEvent / DeboardEvent / NotifyEvent / RocketVisualEvent
-- 全局数据由 Server_Data 提供：profiles / saves / getProfile / checkLevelUp / pushInit / saveProfileToDataStore / loadProfileFromDataStore
-- 场景符号由 Server_Scene 注册：setRocketState / resetRocketToHome / setRocketPromptEnabled / setSeatInteractable /
--   restoreCharacter / teleportPlayerToDefault / refreshHallRockets / launchSiteEnabled / respawnPos
-- ==================== 场景符号安全访问（由 Server_Scene 注册，缺失不致命） ====================
-- 这些符号由 Server_Scene 注册到共享 M 上。若直接 M.xxx(...) / M.rocketStates[x]，一旦遇到
-- 未注册（模块加载顺序 / 场景脚本异常 / 热重载）就抛 "attempt to index nil"；
-- 而收尾链路（cleanupFlight / endFlight / Deboard）里任何一次异常都会截断后续归位与角色恢复，
-- 表现就是"火箭悬停高空不归位 / 玩家回不来 / 控制台一条事件异常"。统一走 callScene / stateOf 兜底。
local function callScene(name, ...)
	local fn = M[name]
	if type(fn) ~= "function" then
		dfprint("[RocketFlight] 场景符号缺失，已跳过: " .. name)
		return false
	end
	local ok, err = pcall(fn, ...)
	if not ok then
		fwarn("[RocketFlight] 场景调用异常 " .. name .. ": " .. tostring(err))
	end
	return ok
end
local function stateOf(rocket)
	local t = M.rocketStates
	if type(t) ~= "table" or not rocket then return nil end
	return t[rocket]
end
-- ==================== 常量与数值工具 ====================
local WORLD_IDX = Config.currentWorld or 1
local WORLD_MAP = (Config.worldMap and Config.worldMap[WORLD_IDX]) or (Config.worldMap and Config.worldMap[1]) or {}
local WORLD_KS = WORLD_MAP.kS or 300
Config.worldBest = Config.worldBest or {}
local worldBestHeight = Config.worldBest[WORLD_IDX] or Config.worldBestHeight or 400
-- vSep：多级分离常量——每模块抗 STAGE_MAX_HITS 次撞击后分离脱落，Stage4 永不分离
local STAGE_MAX_HITS = Config.stageMaxHits or 2   -- 每模块最大抗撞次数（Config 统一配置，所有阶段共用同一数值）
local STAGE_FALL_ACCEL = 10        -- v40（用户拍板）：分离段进入自然下落后的加速度（stud/s²）——60 太快像砸下去，改回 10 慢慢飘落
local AUTO_SEP_INTERVAL = 0.55     -- v37：燃料耗尽后自动逐级分离的间隔（秒）
local STAGE_INHERIT_V = 1.0        -- v40：保留字段（已按用户要求改为 1.0 = 初速度完全等于分离时火箭速度）
local STAGE_MAX_INHERIT = 1000     -- v40：继承速度上限（仅防异常值；正常火箭远低于此值）
local STAGE_GROUND_Y = 0           -- 分离段落地删除阈值（世界 Y 低于该值即销毁）
local STAGE_FALL_SWITCH_V = 3      -- v40：减速曲线把速度收到该值（stud/s）以下后，转自然下落
-- v45：5 个阶段的高度门槛（km），下发给客户端高度条做"5 段均分"映射
local STAGE_HEIGHTS = {}
for i, st in ipairs(Config.stages or {}) do STAGE_HEIGHTS[i] = st.height end
-- v45：高度条"其他玩家头像"广播节流
local flyersAcc = 0
local flyersHadAny = false
local detachedStages = {}        -- v36：已分离模块的归位信息（{model, relCF, idx, collide}）——归位时挂回火箭
local fallingStages = {}          -- vSep：模块级分离下落表（{ model, vel }），独立心跳驱动（不随飞行结束停摆）
-- v60：世界轴对齐包围盒（逐零件 8 角点求世界 min/max）。
-- 不能用 GetBoundingBox().size.Y 当高度：新模板（Rocket1~4）内部零件带旋转残留，
-- 返回的是 OBB，size.Y 可能是世界 X 分量（实测 Rocket2_SLS: 6.17 vs 真实 51.05），
-- 拿它算起飞保护期高度会让“能左右移动”提前太多。
local function worldAABB(model, ignoreName)
	local minV, maxV
	for _, d in ipairs(model:GetDescendants()) do
		if d:IsA("BasePart") and (not ignoreName or d.Name ~= ignoreName) then
			local cf, sz = d.CFrame, d.Size
			local hx, hy, hz = sz.X * 0.5, sz.Y * 0.5, sz.Z * 0.5
			for _, sx in ipairs({ -1, 1 }) do
				for _, sy in ipairs({ -1, 1 }) do
					for _, sk in ipairs({ -1, 1 }) do
						local p = (cf * CFrame.new(hx * sx, hy * sy, hz * sk)).Position
						if not minV then
							minV, maxV = p, p
						else
							minV = Vector3.new(math.min(minV.X, p.X), math.min(minV.Y, p.Y), math.min(minV.Z, p.Z))
							maxV = Vector3.new(math.max(maxV.X, p.X), math.max(maxV.Y, p.Y), math.max(maxV.Z, p.Z))
						end
					end
				end
			end
		end
	end
	if not minV then
		local p = model:GetPivot().Position
		return p, Vector3.zero, p, p
	end
	return (minV + maxV) * 0.5, maxV - minV, minV, maxV
end
-- 保留两位小数：round(x*100+0.5)/100（收益/高度统一口径）
local function round2(x)
	return math.floor((x or 0) * 100 + 0.5) / 100
end
-- 高度统一格式化：<1000m（<1km）显示 "xx.xxm"，≥1000m 显示 "xx.xxkm"（入参为 km）
local function fmtHeight(km)
	km = km or 0
	if km < 1 then
		return string.format("%.2fm", km * 1000)
	end
	return string.format("%.2fkm", km)
end
-- 发射推力 = 火箭推力 × 等级倍率 × 发射系数(蓄力)
-- 理论最大速度 vMax = 发射推力 × 燃料时间
-- 本局解析高度 = 发射推力 × 燃料时间² × 曲线系数
-- 曲线参数（a/d/pa/pd/c）全部取 Config.modelCurves[模型]（见 Config）；不再有全局一套
-- v6.15：火箭 11-13 号/燃料 8-10 号扩展表接入，修复升满级推力回退初始值。
-- 旧实现只查主表（rocketThrust[1..10] / fuelTime[1..7]），11-13 号推力在 rocketThrust11_13、
-- 8-10 号燃料时间在 fuelTime8_10，越界即 nil → 兜底成初始值（0.18 / 3s），
-- 导致商店升满级后推力反而掉回初始。取值函数优先主表、缺失时映射扩展表（参考 priceAt 写法）。
local function thrustAt(id)
	if id and Config.rocketExtraThrust and Config.rocketExtraThrust[id] ~= nil then return Config.rocketExtraThrust[id] end
	if id and Config.rocketThrust[id] ~= nil then
		return Config.rocketThrust[id]
	end
	if id and Config.rocketThrust11_13 then
		return Config.rocketThrust11_13[id - 10]
	end
end
local function fuelTimeAt(id)
	if id and Config.fuelTime[id] ~= nil then
		return Config.fuelTime[id]
	end
	if id and Config.fuelTime8_10 then
		return Config.fuelTime8_10[id - 7]
	end
end
local function modelOfRocket(id)
	return (Config.rocketModelByThrust and Config.rocketModelByThrust[id]) or 1
end

local function launchStats(profile, launchCoeff)
	-- 防御：存档型号/燃料/等级越界时回退安全默认值，防止 startFlight 抛错导致"客户端已切飞行但服务端无推进"
	local thrust = (thrustAt(profile.rocketId) or 0.18) * (Config.levelMult[profile.level] or 1) * launchCoeff
	local fuelTime = fuelTimeAt(profile.fuelId) or 3
	local vMax = thrust * fuelTime
	local height
	local GATE = Config.gateSpeed / (Config.scaleStudsPerKm or 50)   -- 分界以 studs/s 计，÷scale 回 km/s（内部 f.v 为 km/s 域）
	-- 2026-11-29：曲线参数只取 modelCurves（不再有全局一套）
	local mc = (Config.modelCurves and Config.modelCurves[modelOfRocket(profile.rocketId)]) or Config.modelCurves[1]
	local a = mc.a or 2.5
	local d = mc.d or 0.8
	local pa = mc.pa or 0.4
	local pd = mc.pd or 0.25
	local c = mc.c or 1.1
	if vMax > GATE then
		local kv = vMax - GATE
		-- 高速段随余量平滑长出（与《对称减速演示V3》的 sv 同源），跨 GATE 高度连续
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
		height = GATE * t0 / (a + 1)
			+ tauHa * (GATE + kv / 2)
			+ tauHd * (vMax - kv / 2)
			+ tauL * GATE / (d + 1)
	else
		local coeff = 1 / (a + 1) + c / (d + 1)
		height = thrust * fuelTime * fuelTime * coeff
	end
	return thrust, fuelTime, vMax, height
end
-- ==================== 飞行平滑物理（根治持续抽搐 / 相机闪近） ====================
-- v28：物理速度驱动最小核心版（用户定案，恢复 v8 方案语义）——飞行推进期间火箭解锁
-- （Anchored=false）+ 全部件 WeldConstraint 焊死 + 推进帧每帧设 AssemblyLinearVelocity
-- 驱动到公式目标点（物理积分 + 客户端 PhysicsInterpolation → 位置连续）；v28.2 起不再焊角色
-- （角色焊点会把解锁火箭经 Humanoid 钉死在地面）。收尾 disengage（拆焊 + 恢复锚定/碰撞）后再归位，
-- 结算/圆柱控制语义不变。v9 曾因实测抖动回滚到 Anchored+PivotTo 摆位、v15/v21 改为公式摆位，
-- 均已废弃（用户红线：不接受公式摆位方案）。
-- ⚠️【AI 警告·勿改】本模块的物理驱动方案（Anchored=false + WeldConstraint 焊死 + 每帧
-- AssemblyLinearVelocity 驱动 + 不焊角色）是用户多次实测定案的最终架构，禁止再做以下改动：
--   1) 禁止把角色 HRP 重新焊到火箭（RocketCharacterWeld 曾把解锁火箭经 Humanoid 钉死地面，
--      v28.1 DIAG 实测 posY 恒 11.53 不动）；2) 禁止回退到 Anchored+PivotTo/公式摆位驱动
--      （Anchored 部件经网络复制离散跳变 → 相机抽搐，v8/v15/v21 均已实测废弃）；
--   3) 禁止移除 WeldConstraint 焊死（多 Part 解锁后散架）。改前先读 v28/v28.2 注释与历史。
-- 注：状态用模块级全局表存储（Attribute 不支持 Dictionary/数组等表类型，实测报
-- "Dictionary is not a supported attribute type"，会抛错被推进帧 pcall 捕获整帧跳过）
local flightPhysicsStates = {}   -- [rocket] = { saved = {...}, welds = {...} }
local function engageRocketPhysics(rocket, char)
	-- v28：物理速度驱动最小核心版（恢复 v8 方案语义，用户定案）：
	-- 首帧一次性初始化——保存锚定/碰撞/透明度原值 → 全部件关碰撞（障碍 AABB 检测用）→
	-- 全部件解锁（Anchored=false，交物理引擎积分）→ 火箭整体焊死到主部件（防多 Part 解锁散架）→
	-- 角色 HumanoidRootPart 焊到火箭主部件（随动，官方相机平滑连续）。
	-- 后续推进帧由 Heartbeat 每帧设 AssemblyLinearVelocity 驱动目标速度（见推进循环物理驱动块）。
	if not rocket then return end
	if rocket:IsA("Workspace") or rocket == workspace then
		fwarn("[RocketFlight] engage 拒绝：rocket 是 Workspace，不是一枚火箭")
		return
	end
	if flightPhysicsStates[rocket] then return end   -- 幂等保护：历史曾每帧重复 engage 堆积 weld/velCon，多约束目标互相抵消致下坠
	-- v28.3：首帧先整体抬离停靠面 2 stud，断开与锚定 Pad 的接触装配（历史实测：底座贴死锚定 Pad 顶面时
	-- 解锁会形成含锚定件的接触装配，整体钉死，AssemblyLinearVelocity 写入无效）。此时全部件仍 Anchored=true，
	-- PivotTo 整体移动安全；解锁后物理引擎不再与 Pad 接触。
	local liftOk, liftErr = pcall(function()
		rocket:PivotTo(rocket:GetPivot() * CFrame.new(0, 2, 0))
	end)
	dfprint(string.format("[RocketDiag][engage] lift ok=%s err=%s posY=%.2f", tostring(liftOk), tostring(liftErr), rocket:GetPivot().Position.Y))
	local saved = {}
	local welds = {}
		-- v28.6: 结构自愈——确保主件为 CameraAnchor，防 PrimaryPart 被清/回落 FindFirstChildWhichIsA 取错件（油箱）
	local camAnchor = rocket:FindFirstChild("CameraAnchor")
	if not (rocket.PrimaryPart and rocket.PrimaryPart:IsA("BasePart") and rocket.PrimaryPart.Parent == rocket) then
		if not camAnchor or not camAnchor:IsA("BasePart") then
			camAnchor = Instance.new("Part")
			camAnchor.Name = "CameraAnchor"
			camAnchor.Size = Vector3.new(1, 1, 1)
			camAnchor.Transparency = 1
			camAnchor.CanCollide = false
			camAnchor.CanQuery = false
			camAnchor.CanTouch = false
			camAnchor.Anchored = true
			camAnchor.Locked = true
			camAnchor.Parent = rocket
		end
		rocket.PrimaryPart = camAnchor
	end
	local pp = rocket.PrimaryPart or rocket:FindFirstChildWhichIsA("BasePart")
	if not pp then pp = rocket:FindFirstChild("CameraAnchor", true) end
	if not pp then pp = rocket:FindFirstChildWhichIsA("BasePart", true) end
	for _, d in ipairs(rocket:GetDescendants()) do
		if d:IsA("BasePart") then
			saved[d] = { anchored = d.Anchored, collide = d.CanCollide, transparency = d.Transparency }
			pcall(function() d.CanCollide = false end)
			pcall(function() d.Anchored = false end)
			-- 焊死到主部件：多 Part 火箭解锁后靠 WeldConstraint 保持整体（单 Part 火箭跳过）
			if pp and d ~= pp then
				-- v28.5：改用 Legacy Weld 硬焊接，父级主件带子级整体飞。
				-- WeldConstraint 依赖物理装配体异步合并，跨 Stage 子 Model 时偶发不合并，
				-- 导致只驱动主件、子级留在原地（用户实测"只剩引擎飞"）。
				-- Legacy Weld 立即锁定相对 CFrame（C0），主件移动时全部子级被硬约束强制跟随。
				local wok = pcall(function()
					local w = Instance.new("Weld")
					w.Name = "RocketFlightWeld"
					w.Part0 = pp
					w.Part1 = d
					w.C0 = pp.CFrame:ToObjectSpace(d.CFrame)
					w.Parent = d
					welds[#welds + 1] = w
				end)
				if not wok then
					fwarn(string.format("[RocketDiag][engage] weld fail %s -> %s", tostring(pp and pp.Name or "?"), tostring(d.Name)))
				end
			end
		end
	end
	if rocket:IsA("BasePart") then
		saved[rocket] = { anchored = rocket.Anchored, collide = rocket.CanCollide, transparency = rocket.Transparency }
		pcall(function() rocket.CanCollide = false end)
		pcall(function() rocket.Anchored = false end)
	end
	-- v28.2 修复：不再把角色焊到火箭主部件。根因：登机时角色站发射台地面，hideCharacter
	-- 仅设 CanCollide=false/Transparency=1，Humanoid 站立模拟仍把 HRP 钉在地面位置；
	-- WeldConstraint（RocketCharacterWeld）把已解锁的火箭整体经 HRP 拖死在地面（v28.1 DIAG
	-- 实测 anch=0/18、velY=wantY 但 posY 恒 11.53）。角色透明后无随动视觉意义、相机跟主部件
	-- 不依赖角色焊点，删除该焊块（方案 A，最小侵入）；角色保持原地透明，飞行结束 restoreCharacter。
	local partCount = 0
	for _ in pairs(saved) do partCount = partCount + 1 end
		local stageSummary, topSummary = {}, {}
	for _, d in ipairs(rocket:GetDescendants()) do
		if d:IsA("BasePart") then
			local par = d.Parent
			if par == rocket then
				topSummary[#topSummary + 1] = d.Name
			else
				stageSummary[par.Name] = (stageSummary[par.Name] or 0) + 1
			end
		end
	end
	local ss = {}
	for k, v in pairs(stageSummary) do ss[#ss + 1] = k .. "=" .. v end
	table.sort(ss)
	local fuelInfo = "nofuel"
	local fuelPart = rocket:FindFirstChild("Stage2") and rocket:FindFirstChild("Stage2"):FindFirstChild("Fuel")
	if fuelPart then
		local isWelded = false
		for _, w in ipairs(welds) do
			if w.Part1 == fuelPart then isWelded = true break end
		end
		fuelInfo = string.format("anch=%s wel=%s", tostring(fuelPart.Anchored), tostring(isWelded))
	end
	local wp = {}
	for _, w in ipairs(welds) do
		local p1n = w.Part1 and w.Part1.Parent and w.Part1.Parent.Name or "?"
		wp[p1n] = (wp[p1n] or 0) + 1
	end
	local wps = {}
	for k, v in pairs(wp) do wps[#wps + 1] = k .. "=" .. v end
	table.sort(wps)
	dfprint(string.format("[RocketDiag][engage] %s | PrimaryPart=%s | pp=%s | baseParts=%d | welds=%d | stages=%s | top=%s | weldP1=%s | fuel=%s | lift=2",
		rocket:GetFullName(), tostring(rocket.PrimaryPart and rocket.PrimaryPart:GetFullName() or "nil"),
		tostring(pp and pp:GetFullName() or "nil"), partCount, #welds, table.concat(ss, ","), table.concat(topSummary, ","), table.concat(wps, ","), fuelInfo))
	flightPhysicsStates[rocket] = { saved = saved, welds = welds, velCon = nil }
	-- v74：起飞前清掉上一轮分离留下的视觉中心偏移
	pcall(function() rocket:SetAttribute("CameraCenterOffset", Vector3.zero) end)
	-- v68（关键）：姿态约束。多级分离后剩余箭体重心高于锚点，重力矩会把机身整体拽倒
	-- （实测 0°→69°→81°，阶跃式，冻结倾斜控制也无效 → AssemblyAngularVelocity 压不住）。
	-- 用 AlignOrientation 刚性锁 roll/pitch，yaw 与转向倾斜由推进帧写目标 CFrame。
	do
		local pp2 = rocket:IsA("BasePart") and rocket or rocket.PrimaryPart
		if pp2 then
			local att = pp2:FindFirstChild("ZZPoseAtt")
			if not att then
				att = Instance.new("Attachment")
				att.Name = "ZZPoseAtt"
				att.Parent = pp2
			end
			local ao = pp2:FindFirstChild("ZZPoseAlign")
			if not ao then
				ao = Instance.new("AlignOrientation")
				ao.Name = "ZZPoseAlign"
				ao.Mode = Enum.OrientationAlignmentMode.OneAttachment
				ao.Attachment0 = att
				ao.RigidityEnabled = true
				ao.Parent = pp2
			end
			-- 玩家飞行：客户端权威横移时由客户端 CFrame 控制姿态，刚性约束会抢方向导致抖动，关掉
			if ao then ao.Enabled = (char == nil) end
		end
	end
end
local function disengageRocketPhysics(rocket)
	-- v28：物理版收尾——先拆除本飞行建立的 WeldConstraint（火箭整体焊；v28.2 起无角色焊点），
	-- 再恢复锚定/碰撞/透明度原值，并清理残留驱动约束（防御，正常不应存在）。
	if not rocket then return end
	local st = flightPhysicsStates[rocket]
	pcall(function()
		-- v28：拆除飞行 WeldConstraint（火箭焊死；v28.2 起无角色焊点），防收尾后火箭被拖住
		if st and st.welds then
			for _, w in ipairs(st.welds) do
				pcall(function()
					if w and w.Parent then w:Destroy() end
				end)
			end
			st.welds = {}
		end
		local pv
		if rocket:IsA("BasePart") then
			pv = rocket
		else
			pv = rocket.PrimaryPart or rocket:FindFirstChildWhichIsA("BasePart")
		end
		if pv then
			pcall(function() pv:SetNetworkOwner(nil) end)   -- 收尾把所有权还给服务端
			local vc = pv:FindFirstChild("RocketDriveVelocity")
			if vc and vc:IsA("LinearVelocity") then
				vc.Enabled = false
				vc:Destroy()
			end
			pcall(function() pv.AssemblyLinearVelocity = Vector3.new() end)
		end
		if st and st.saved then
			for _, d in ipairs(rocket:GetDescendants()) do
				if d:IsA("BasePart") then
					local s = st.saved[d]
					pcall(function() d.Anchored = (s and s.anchored) ~= nil and s.anchored or true end)
					pcall(function() d.CanCollide = (s and s.collide) ~= nil and s.collide or false end)
					pcall(function() d.Transparency = (s and s.transparency) ~= nil and s.transparency or 0 end)   -- v16：恢复可见
				end
			end
			if rocket:IsA("BasePart") then
				local s = st.saved[rocket]
				pcall(function() rocket.Anchored = (s and s.anchored) ~= nil and s.anchored or true end)
				pcall(function() rocket.CanCollide = (s and s.collide) ~= nil and s.collide or false end)
				pcall(function() rocket.Transparency = (s and s.transparency) ~= nil and s.transparency or 0 end)   -- v16：恢复可见
			end
		end
	end)
	-- v68：拆除姿态约束
	do
		local pp3 = rocket:IsA("BasePart") and rocket or rocket.PrimaryPart
		if pp3 then
			local ao = pp3:FindFirstChild("ZZPoseAlign")
			if ao then pcall(function() ao:Destroy() end) end
			local att = pp3:FindFirstChild("ZZPoseAtt")
			if att then pcall(function() att:Destroy() end) end
		end
	end
	flightPhysicsStates[rocket] = nil
end
local function stageForHeight(h)
	local acc = 0
	for i, st in ipairs(Config.stages) do
		acc = st.height
		if h <= acc + 0.001 then return i, st end
	end
	return #Config.stages, Config.stages[#Config.stages]
end
-- ==================== 手动障碍检测（代替原随机概率碰撞） ====================
-- 障碍全部放在 workspace 下的 Obstacles 文件夹中，按名字前缀区分类型：
--   Soft_*    软障碍（云/碎片/星云类）    → 命中减速与 Hard_ 统一按 Config.obstacleHardReduction[阶段]（v3.8 起不再使用 obstacleSoftReduction）
--   Hard_*    硬障碍（飞机/陨石/建筑类）  → 命中按 Config.obstacleHardReduction[阶段] 减速
--   Field_N   区域性磁场（透明区域 Part） → 进入区域内持续减速 N/秒（如 Field_2 = 每秒 -2）
-- 支持单 Part 或整模型（GetBoundingBox 取包围盒），放置后立即生效、无需重载
local OBSTACLE_HIT_CD = 0.6   -- 同玩家两次碰撞最小间隔（2026-11-29：0.3→0.6，云墙里会被连撞 7–11 次）
-- v6.34：物理真实速度（studs/s）低于该值视为"火箭已停止"——结束判定/收尾冻结/Field 冻结
-- 必须等物理实际停住才允许，防止解析公式速度被障碍扣到 0 时物理仍在爬升造成"300km 就提前结算"
local PHYS_STOP_V = 4.0
-- v32：圆周半径纠偏——纯切向速度驱动没有半径闭环，物理相位滞后/平滑会让半径缓慢内缩或振荡
-- （长时间单向转弯尤其明显）。径向速度 = 误差 × K，限幅 RADIAL_MAX studs/s。
local RADIAL_K = 1.0        -- 纠偏增益（1/s）
local RADIAL_MAX = 60       -- 纠偏最大速度（studs/s）
-- v33：动态半径（超速扩圈/回落收圈）——速度超过临界(GATE)后平滑扩到远圈半径，回落到临界以下平滑收回复飞半径。
-- v39：半径参数全部改由 Config.radius 驱动（不写定值）：farMult 外圈倍率 / leadV 减速段提前收圈 /
--       transK 转移速率 = 垂直速度 × transK（跟垂直速度挂钩、不固定时长）/ transMaxV 过渡期径向纠偏上限。
--       内半径 = 起飞半径（发射台到圆心距离，保持原样）；外圈半径以后调整只改 Config.radius.farMult。
-- v36：外扩倾斜（半径扩圈时顶部朝圆外）——倾角 = 扩圈进度 × 最大角，P 控制绕切线轴叠加到角速度；内圈自动回正。
local TILT_MAX = math.rad(12)   -- 外扩最大倾角（弧度，约 12°）
local TILT_K = 5.0             -- 倾角 P 控制增益（1/s）
local TILT_MAX_RATE = 3.0      -- v43：倾角角速度上限（rad/s）——火箭自转与圆周方向反向，机身相对倾角方向以 2ω 转，上限必须 ≥2ω 才能跟上（旧 1.5 会拖尾抖动）
local TILT_RETURN_RATE = 3.5  -- v43：回正/收圈阶段倾角角速度上限（rad/s，比倾斜略快，保证松手后跟得上）
-- v43：梯形速度曲线的位移函数（前 20% 匀加速、中段匀速、后 30% 匀减速），总位移归一化为 1。
-- 外扩半径用它推进：径向速度全程可见（不像 smoothstep 两端速度≈0），倾角才能“慢慢外倾→保持→逐渐回正”。
local TRAP_A, TRAP_B = 0.2, 0.7
local TRAP_V = 1 / (TRAP_A / 2 + (TRAP_B - TRAP_A) + (1 - TRAP_B) / 2)
local function trapEase(u)
	u = math.clamp(u, 0, 1)
	if u <= TRAP_A then
		return TRAP_V * u * u / (2 * TRAP_A)
	elseif u <= TRAP_B then
		return TRAP_V * (TRAP_A / 2 + (u - TRAP_A))
	else
		local w = 1 - u
		return TRAP_V * (TRAP_A / 2 + (TRAP_B - TRAP_A) + ((1 - TRAP_B) / 2 - w * w / (2 * (1 - TRAP_B))))
	end
end
-- v7：低等级起步保底净上升速度（studs/s）——见推进帧 velY 保底（防"飞不起来"）
local MIN_RISE_VEL = 6.0   -- v9：原 2.0 太低，低等级起步肉眼几乎不可见，可复现"飞不起来"；提至 6.0
local HIT_SLOW_TIME = 1.2    -- v5.2：障碍命中后的可见减速窗口（秒）——accel/decel 公式每帧重置 f.v，
-- v7.0：穿缝奖励（用户拍板：穿过缝隙给钱）——金额 = 扣速(reduction, studs/s) × HIT_SLOW_TIME(1.2s) 折算：
--   reduction×HIT_SLOW_TIME 即"扣速这段窗口少走的距离(studs)"，÷scaleStudsPerKm 转 km，
--   ×coinPerDistance × 重生金币倍率，保留两位小数原样展示；撞障碍不再给补偿，仅保留减速效果。
local function obstacleCoinReward(reduction, profile, f)
	-- 2026-11-30：补偿按“这一撞还会影响的剩余爬升时长”估算，不再只算 1.2s 窗口（之前几乎为 0）
	local scale = Config.scaleStudsPerKm or 50
	local remain = HIT_SLOW_TIME
	if f then
		local T = f.fuelTotalMax or 0
		local burnLeft = math.max(0, (f.fuelTime or f.t or 0) - (f.t or 0))
		local decel = (f.mc and f.mc.c or 1.1) * T
		remain = burnLeft + decel * 0.5
		if remain <= 0.1 then remain = HIT_SLOW_TIME end
	end
	local lostKm = (reduction or 0) / scale * remain
	local mult = 1
	local rb = Config.rebirth
	if rb and rb.coinMult then
		mult = rb.coinMult[math.min((profile and profile.rebirths or 0) + 1, #rb.coinMult)] or 1
	end
	return round2(lostKm * Config.coinPerDistance * (Config.obstacleCompensationPct or 0.5) * mult)
end
--       若只扣一次，下一帧被公式覆盖视觉上"无减速"，窗口内每帧持续扣除
-- v6.30：收尾阈值（vMax 比例）——减速段末期公式速度低于该比例视为"飞行已收尾"，
-- 此时障碍命中不再开回升窗口（0.8s 冷却 < 1.2s 窗口，障碍堆里无缝续窗 + 回升把 v 拉回小正值，
-- 零速计时被 hitSlow 豁免与 v>0 双重清零 → 飞行长时间不结束），改为直接归零冻结交零速计时结算
local CLOSE_PHASE_V_RATIO = 0.03   -- v6.30：v ≤ vMax×3% 触发收尾（vMax 500 → 阈值 15 studs/s）
local DEBUG_HIT = false      -- v5.2 诊断开关：命中/扫描时打印火箭位置、云朵包围盒、扣速值，已关（用户要求关闭 diag 日志）
local function obstacleBox(inst)
	if inst:IsA("BasePart") then
		return inst.Position, inst.Size
	end
	-- 生成障碍（Gen_*）Model 自带权威检测盒 Hitbox（透明、尺寸已含 hb 加宽调整），
	-- 优先读 Hitbox 避免 GetBoundingBox 纳入隐形子件致虚空碰撞；旧手动障碍无 Hitbox 才回退
	local hb = inst:FindFirstChild("Hitbox", true)
	if hb and hb:IsA("BasePart") then
		return hb.Position, hb.Size
	end
	local cf, size = inst:GetBoundingBox()
	return cf.Position, size
end
-- v40：多碰撞箱（Hitbox*）收集。约定：任何名字以 "Hitbox" 开头的 BasePart 都是独立检测盒，
-- 火箭与障碍均收集全部 Hitbox* 做多盒相交检测；无 Hitbox* 才回退单盒/圆柱。
-- 返回 { { center=Vector3, size=Vector3 }, ... }（世界坐标）
local function collectHitboxBoxes(inst)
	local boxes = {}
	for _, d in ipairs(inst:GetDescendants()) do
		if d:IsA("BasePart") and d.Name:sub(1, 6) == "Hitbox" then
			boxes[#boxes + 1] = { center = d.Position, size = d.Size }
		end
	end
	return boxes
end
-- v40：障碍检测盒列表：优先收集全部 Hitbox*（多盒），无则回退原规则单盒（kind=="cloud" 走 cloudAabbBox，其余 obstacleBox）
local function obstacleBoxesFor(inst, kind)
	local boxes = collectHitboxBoxes(inst)
	if #boxes > 0 then return boxes end
	local center, size
	if kind == "soft" or kind == "cloud" then   -- v46：云朵归为 soft
		center, size = cloudAabbBox(inst)
	else
		center, size = obstacleBox(inst)
	end
	return { { center = center, size = size } }
end
-- v6.14：障碍目录多级递归收集。
-- 旧实现只遍历 Obstacles 直接子级（一层），层级稍深全部漏检；且 Folder 容器名字含 Soft_/Hard_ 前缀，
-- 若被当障碍处理会因无 GetBoundingBox 报错。collectObstacles 递归下钻：BasePart/Model 是障碍实例直接收集，
-- Folder 容器只作下钻通道跳过（不参与检测）。
local function collectObstacles(folder, out)
	for _, inst in ipairs(folder:GetChildren()) do
		if inst:IsA("BasePart") or inst:IsA("Model") then
			out[#out + 1] = inst
		elseif inst:IsA("Folder") then
			collectObstacles(inst, out)
		end
	end
end
-- v5.4：云朵专用检测盒。根因：31 朵云全是 Part 类型，本体 Size 仅 1.0~1.5 studs，
-- 视觉靠 SpecialMesh 放大成几十 studs，旧 obstacleBox 取本体小盒 → 火箭穿过视觉云但碰不到小盒，
-- AABB 永不命中（Touched=0 AABB=31）。v5.4 修复：Hitbox 盒与 SpecialMesh 放大盒**逐轴取 max**
-- 作为最终检测盒，修复"只有一种盒时漏命中 / 火箭视觉穿云十几 studs 才撞上"的卡位问题。规则：
--   Model 云朵   → GetBoundingBox（已含子级 Hitbox/全部视觉 Part 体积）
--   Part 云朵    → ① 递归找子级名 Hitbox 的 BasePart → 该 Size 为候选盒 A；
--                 ② 无 Hitbox 但有 SpecialMesh（Part 本体 + SpecialMesh 子级放大视觉）→
--                    Part.Size × SpecialMesh.Scale 各轴乘积为候选盒 B；
--                 ③ A、B 都存在 → 逐轴取 max 作为最终检测盒；只有其一 → 用它；
--                    都无 → 回退 Part 自身（视觉=本体，无放大）；
--                 ④ MeshPart → 自身 Size（Size 已反映 mesh 实际体积，不乘 Scale）。
-- 中心点：有有效 Hitbox 用 Hitbox.Position，否则 Part.Position。
-- cloudBoxCandidates 返回 (hbBox, meshBox, center, size)，供 SCAN 日志同时打印两候选盒与最终盒。
local function cloudBoxCandidates(inst)
	if inst:IsA("Model") then
		-- 生成云朵 Model 优先读子级 Hitbox（权威检测盒），无 Hitbox 才 GetBoundingBox
		local hb = inst:FindFirstChild("Hitbox", true)
		if hb and hb:IsA("BasePart") then
			return nil, nil, hb.Position, hb.Size
		end
		local cf, size = inst:GetBoundingBox()
		return nil, nil, cf.Position, size
	end
	if not inst:IsA("BasePart") then
		return nil, nil, inst.Position, inst.Size
	end
	local hbBox, meshBox
	local hb = inst:FindFirstChild("Hitbox", true)
	if hb and hb:IsA("BasePart") then
		hbBox = hb.Size
	end
	if not inst:IsA("MeshPart") then
		local mesh = inst:FindFirstChildOfClass("SpecialMesh")
		if mesh then
			local sc = mesh.Scale
			meshBox = Vector3.new(inst.Size.X * sc.X, inst.Size.Y * sc.Y, inst.Size.Z * sc.Z)
		end
	end
	local size
	if hbBox and meshBox then
		size = Vector3.new(
			math.max(hbBox.X, meshBox.X),
			math.max(hbBox.Y, meshBox.Y),
			math.max(hbBox.Z, meshBox.Z))
	elseif hbBox then
		size = hbBox
	elseif meshBox then
		size = meshBox
	else
		size = inst.Size
	end
	local center = (hb and hb:IsA("BasePart")) and hb.Position or inst.Position
	return hbBox, meshBox, center, size
end
local function cloudAabbBox(inst)
	local _, _, center, size = cloudBoxCandidates(inst)
	return center, size
end
local function inBox(pos, center, size)
	local d = pos - center
	return math.abs(d.X) <= size.X / 2 and math.abs(d.Y) <= size.Y / 2 and math.abs(d.Z) <= size.Z / 2
end
-- v6：AABB 相交判断（云的碰撞箱 vs 火箭的碰撞箱）。两盒中心距各轴 ≤ 两盒半宽之和即视为碰撞
local function boxesOverlap(aCenter, aSize, bCenter, bSize)
	return math.abs(aCenter.X - bCenter.X) <= (aSize.X + bSize.X) / 2
		and math.abs(aCenter.Y - bCenter.Y) <= (aSize.Y + bSize.Y) / 2
		and math.abs(aCenter.Z - bCenter.Z) <= (aSize.Z + bSize.Z) / 2
end
-- ==================== v36：火箭检测体 = 竖直圆柱（XZ 圆 + Y 区间） ====================
-- 为什么不再用 AABB：
--   ① 尺寸在起飞时量一次，**分离后不更新** → 飞了一半还在用整枚火箭的盒子；
--   ② AABB 随旋转膨胀：细长箭体自转 45° 时宽变成 √2 倍 → “模型没碰到也扣速”。
-- 火箭永远竖直（自转只绕 Y 轴），所以用圆柱做检测体对自转完全不变；
-- 半径 = 每个零件的「水平偏移 + 自身水平半宽」取最大值，贴合真实外形。
-- 分离时清空缓存，下帧用剩余模块重算（自动跟着新模型）。
local function measureRocketCylinder(rocket, base)
	local maxR, minY, maxY = 0, math.huge, -math.huge
	local main = rocket.PrimaryPart
	for _, d in ipairs(rocket:GetDescendants()) do
		if d:IsA("BasePart") and d ~= main then
			local p = d.Position
			local dx, dz = p.X - base.X, p.Z - base.Z
			local horiz = math.sqrt(dx * dx + dz * dz)
			local halfSpan = math.max(d.Size.X, d.Size.Z) * 0.5
			if horiz + halfSpan > maxR then maxR = horiz + halfSpan end
			if p.Y - d.Size.Y * 0.5 < minY then minY = p.Y - d.Size.Y * 0.5 end
			if p.Y + d.Size.Y * 0.5 > maxY then maxY = p.Y + d.Size.Y * 0.5 end
		end
	end
	if maxR <= 0 or minY == math.huge then
		return 2, 0, 4
	end
	return maxR, (minY + maxY) * 0.5 - base.Y, math.max(maxY - minY, 1)
end
-- v40：火箭检测体 = 优先多碰撞箱（Hitbox* 多盒，世界坐标），无 Hitbox* 回退 v36 圆柱。
-- 多盒模式：分离时阶段 Model 被 SetParent 到 workspace → GetDescendants 不再包含该段 →
-- 下帧重算自动丢弃对应盒；detachCurrentStage 同步清缓存强制重算，双保险。
local function measureRocketShapes(rocket, base)
	local boxes = collectHitboxBoxes(rocket)
	if #boxes > 0 then
		-- vFix：boxes 存相对火箭基准（base）的偏移，检测时每帧 + 当前 rBasePos 还原世界中心；
		-- 否则世界绝对中心只在首帧量取一次，火箭飞高后检测盒不随飞 → 高空完全无碰撞
		for _, b in ipairs(boxes) do
			b.center = b.center - base
		end
		return "boxes", boxes
	end
	local R, offY, H = measureRocketCylinder(rocket, base)
	return "cyl", R, offY, H
end
-- 圆柱（中心 center、半径 r、高 h）与轴对齐盒（bCenter/bSize）相交
local function cylinderHitsBox(center, r, h, bCenter, bSize)
	if math.abs(center.Y - bCenter.Y) > (h * 0.5 + bSize.Y * 0.5) then
		return false
	end
	-- XZ：圆心到矩形的最近点距离 ≤ 半径
	local qx = math.max(math.abs(center.X - bCenter.X) - bSize.X * 0.5, 0)
	local qz = math.max(math.abs(center.Z - bCenter.Z) - bSize.Z * 0.5, 0)
	return (qx * qx + qz * qz) <= (r * r)
end
-- v40：火箭检测体 vs 障碍检测盒列表，任一对相交即命中。
-- 多盒模式：火箭盒（f._rocketBoxes）与障碍盒两两 boxesOverlap；
-- 圆柱回退：火箭圆柱与每个障碍盒 cylinderHitsBox。
local function rocketShapesHit(f, rBasePos, obBoxes)
	if f._rShapeKind == "boxes" then
		for _, rb in ipairs(f._rocketBoxes or {}) do
			-- vFix：rb.center 是相对起飞基准的偏移，每帧加当前 rBasePos 还原世界中心
			local rc = rb.center + rBasePos
			for _, obb in ipairs(obBoxes) do
				if boxesOverlap(rc, rb.size, obb.center, obb.size) then return true end
			end
		end
		return false
	end
	local rCenter = Vector3.new(rBasePos.X, rBasePos.Y + (f._cylOffY or 0), rBasePos.Z)
	local rR, rH = f._cylR or 2, f._cylH or 4
	for _, obb in ipairs(obBoxes) do
		if cylinderHitsBox(rCenter, rR, rH, obb.center, obb.size) then return true end
	end
	return false
end
-- ==================== 云朵障碍系统（识别用户手动放置，Touched + AABB 双链路） ====================
-- v5：云朵是用户在场景中手动放置的障碍，服务端不再自动生成（已移除 spawnCloudSystem）。
-- 识别范围：
--   1) workspace.Clouds 文件夹下：含子级 Hitbox（CanTouch=true）的 Model → 绑定 Hitbox.Touched；
--      无有效 Hitbox 的 Part/Model → 纳入 userCloudsAABB（每帧 AABB 检测）。
--   2) workspace.Obstacles 下名字含 "Cloud" 的对象：含 Hitbox 的 Model → 绑定 Touched 并从 AABB 排除
--      （防双扣）；无 Hitbox 的 → 由 AABB 检测（Soft_/Hard_/Field_ 原有分支保留，此处仅补 Cloud 前缀）。
-- 命中统一触发：reduction = obstacleHardReduction[stageIdx] × random(0.8~1.2)（studs/s 绝对扣速，cWicoo 表值）、f.v -= reduction、
--   撞零冻结、NotifyEvent type="hit"、云朵本体护体透明+无碰撞 3 秒恢复（撞了穿过云短暂消失）；
--   0.8s 冷却（OBSTACLE_HIT_CD / f.lastHit）防连撞。客户端 SubSpeed 显示已完整无需改。
local CLOUD_SHIELD_TIME = 3          -- 护体/消失恢复时间（秒）
local userCloudsAABB = {}            -- 无 Hitbox 的云朵（每帧 AABB 检测）
local cloudTouchedSet = {}           -- 已绑定 Hitbox.Touched 的 Model（AABB 检测跳过，防双扣）
local shieldStore = {}               -- 云朵护体状态（原始 Transparency/CanCollide 备份，护体后恢复原值）

-- ==================== v6.55 障碍检测性能优化（静态缓存 + 每帧纯数学 AABB） ====================
-- 根因：GeneratedObstacles 开房时一次性生成、飞行期间静态，旧实现每帧对全部障碍递归 collectObstacles +
-- 逐个 FindFirstChild/GetBoundingBox（约867个 × 玩家数），拖垮服务端 Heartbeat → 操纵延迟。
-- 优化：首次构建缓存（障碍列表 + 一次性量取检测盒与类型标记），之后每帧仅纯数学 boxesOverlap。
-- 准确性保证：类型判定（Field/Cloud/普通）、检测盒来源（cloudAabbBox vs obstacleBox）、
--   冷却/护体标记均与原每帧逻辑一致；云朵护体只改 Transparency/CanCollide 不销毁，缓存盒恒定。
-- 注意：GeneratedObstacles 为静态自动生成目录；用户手动/动态云朵在 userCloudsAABB/cloudTouchedSet
--   实时链路，其检测盒同样一次性缓存复用（v6.55c），新出现实例才实时查询兜底。
local OBSTACLE_BUCKET_STUDS = 200     -- 高度带分桶步长（studs）：每帧只遍历火箭所在桶的障碍，桶覆盖登记保证不漏检
local obstacleCache = nil              -- 静态障碍快照（检测盒/类型/减速标记）
local obstacleBuckets = nil            -- 高度带分桶索引：bucketKey -> [ob, ...]（每个障碍登记其 Y 跨度覆盖的所有桶）
local obByInst = nil                   -- inst -> ob（客户端 HitEvent 上报后按实例查缓存）
local cloudTouchedBoxes = {}           -- 已绑定 Touched 云朵的检测盒缓存（inst -> {center,size}，v6.55c 复用）
local userCloudBoxes = {}              -- 无 Hitbox 用户云朵的检测盒缓存（inst -> {center,size}，v6.55c 复用）
-- v46：障碍类型判定（数据驱动）——生成名 Gen_<模板名>_<序号> 精确取模板名查 Config.obstacleTypes；
-- 查不到再按旧规则兜底（手放的 Soft_/Hard_/Field_/Cloud_ 障碍）。
-- 旧实现是名字子串 if/else（含 "Cloud"→cloud、含 "Fueltank"→fueltank），
-- 加类型要改三处、且 "CloudStorm" 这类新名字会被误判成云。
local OBSTACLE_TYPES = Config.obstacleTypes or {}
local OBSTACLE_KIND_CFG = Config.obstacleKinds or {}
local function classifyObstacle(inst)
	local name = inst.Name
	local tpl = name:match("^Gen_(.-)_%d+$")
	if tpl and OBSTACLE_TYPES[tpl] then return OBSTACLE_TYPES[tpl], nil end
	if name:sub(1, 6) == "Field_" then return "field", tonumber(name:sub(7)) or 1 end
	if name:sub(1, 4) == "Soft" then return "soft", nil end
	if name:find("Cloud", 1, true) then return "soft", nil end
	if name:find("Fueltank", 1, true) then return "fuel", nil end
	return "hard", nil
end
local function buildObstacleCache()
	local folder = workspace:FindFirstChild("GeneratedObstacles")
	if not folder then return nil end
	-- v6.55d：重建前清空云朵盒缓存（prime 可能早于云朵绑定执行，二次构建时防旧实例残留）
	cloudTouchedBoxes = {}
	userCloudBoxes = {}
	local obInsts = {}
	collectObstacles(folder, obInsts)
	local cache = {}
	local buckets = {}
	local obMap = {}
	-- 分桶覆盖登记：障碍按中心 Y ± size.Y/2 覆盖的所有桶登记，火箭所在桶必包含其 Y 跨度内全部障碍，无漏检
	local function addToBuckets(o, cy, sy)
		local b0 = math.floor((cy - sy * 0.5) / OBSTACLE_BUCKET_STUDS)
		local b1 = math.floor((cy + sy * 0.5) / OBSTACLE_BUCKET_STUDS)
		for b = b0, b1 do
			local t = buckets[b]
			if not t then t = {}; buckets[b] = t end
			t[#t + 1] = o
		end
	end
	for _, inst in ipairs(obInsts) do
		local name = inst.Name
		-- v5：已绑定 Hitbox.Touched 的云朵 Model 走 Touched 链路，AABB 检测跳过防双扣；
		-- v6.55c：其 AABB 盒同样一次性缓存到 cloudTouchedBoxes，每帧兜底循环零引擎调用
		if cloudTouchedSet[inst] then
			local c1, s1 = cloudAabbBox(inst)
			cloudTouchedBoxes[inst] = { center = c1, size = s1 }
			continue
		end
		local kind, decay = classifyObstacle(inst)   -- v46：模板名 → 类型（数据驱动）
		-- v40：障碍检测盒改多盒（Hitbox* 收集），无则回退单盒；分桶按所有盒 Y 跨度覆盖登记
		local boxes = obstacleBoxesFor(inst, kind)
		local o = {
			inst = inst,
			name = name,
			kind = kind,
			boxes = boxes,
			decay = decay,
			-- vFueltank3：燃料罐命中后隐藏重生中置 false，重生后置 true（普通障碍恒 true）
			active = true,
		}
		cache[#cache + 1] = o
		obMap[inst] = o
		for _, bx in ipairs(boxes) do
			addToBuckets(o, bx.center.Y, bx.size.Y)
		end
	end
	return cache, buckets, obMap
end
-- 2026-11-30：障碍改客户端每局本地生成，服务端不再刷地形（保留名空实现避免旧调用）
M.refreshObstacleMap = function() return false end
-- 火箭识别：遍历飞行状态表，命中对象（Part）属于某飞行中火箭 f.rocket 或该玩家角色
-- （玩家角色已 Weld 到火箭随动，故角色 Part 撞云同样算火箭命中）
local function findFlyerByHit(hit)
	for player, profile in pairs(M.profiles) do
		local f = profile.flying
		if not f then continue end
		local rocket = f.rocket
		if rocket and hit:IsDescendantOf(rocket) then
			return player, f
		end
		local char = player.Character
		if char and hit:IsDescendantOf(char) then
			return player, f
		end
	end
	return nil
end
-- 获取/创建云朵护体状态（记录原始透明/碰撞值，护体后恢复原样，兼容用户自定义半透明云）
local function getCloudShield(cloudModel)
	local st = shieldStore[cloudModel]
	if st then return st end
	-- v5.2：Part 云朵视觉本体就是自身（SpecialMesh 是子级，透明 Part 时 mesh 随整体消失），
	--        直接以 cloudModel 为 main；Model 云朵递归找 Soft_Cloud / 第一个非 Hitbox 视觉 Part。
	local main
	if cloudModel:IsA("BasePart") then
		main = cloudModel
	else
		main = cloudModel:FindFirstChild("Soft_Cloud", true)
		if not main then
			for _, b in ipairs(cloudModel:GetDescendants()) do
				if b:IsA("BasePart") and b.Name ~= "Hitbox" then main = b break end
			end
		end
	end
	local hb = cloudModel:FindFirstChild("Hitbox", true)
	-- v5.2：Part 根下可能嵌套多个视觉 Part（本体 + 装饰），一并纳入护体透明；
	--        Part 云朵无子级视觉时列表为空，透明 main 即让整体（含 mesh）消失。
	local visuals = {}
	for _, b in ipairs(cloudModel:GetDescendants()) do
		if b:IsA("BasePart") and b ~= main and b ~= hb and b.Name ~= "Hitbox" then
			visuals[#visuals + 1] = b
		end
	end
	st = {
		main = main,
		visuals = visuals,
		hb = hb,
		origMainT = main and main.Transparency or 1,
		origMainC = main and main.CanCollide or false,
		origVisT = {},
		origVisC = {},
		origHbTouch = hb and hb.CanTouch or false,
		origHbC = hb and hb.CanCollide or false,
		protecting = false,
	}
	for i, v in ipairs(visuals) do
		st.origVisT[i] = v.Transparency
		st.origVisC[i] = v.CanCollide
	end
	shieldStore[cloudModel] = st
	return st
end
-- 护体：云本体透明+无碰撞（撞了穿过云短暂消失），Hitbox 同步暂停触碰，3 秒后恢复
local function shieldCloud(cloudModel)
	local st = getCloudShield(cloudModel)
	if not st or st.protecting then return end
	st.protecting = true
	if st.main then
		st.main.Transparency = 1
		st.main.CanCollide = false
	end
	for i, v in ipairs(st.visuals) do
		v.Transparency = 1
		v.CanCollide = false
	end
	if st.hb and st.hb ~= st.main then
		st.hb.CanTouch = false
		st.hb.CanCollide = false
	end
	task.delay(CLOUD_SHIELD_TIME, function()
		if not cloudModel or not cloudModel.Parent then shieldStore[cloudModel] = nil return end
		if st.main then
			st.main.Transparency = st.origMainT
			st.main.CanCollide = st.origMainC
		end
		for i, v in ipairs(st.visuals) do
			v.Transparency = st.origVisT[i]
			v.CanCollide = st.origVisC[i]
		end
		if st.hb and st.hb ~= st.main then
			st.hb.CanTouch = st.origHbTouch
			st.hb.CanCollide = st.origHbC
		end
		st.protecting = false
	end)
end
-- 障碍减速量级。f.v 单位 studs/s（vMax=推力×燃料时间，可达 500+ studs/s；内部速度
-- studs/s × kS = km/h，÷3.6 为 HUD 的 m/s）。reduction = obstacleHardReduction[stage] × random(0.8~1.2)
-- （studs/s 绝对扣速，飞书 cWicoo 表值 6/10/17/26/33 逐阶段递增）。
-- 另按当前速度分级限幅（v5.6：v<2 只扣 ≤15%、v<5 只扣 ≤25%、否则 ≤40%），避免加速段早期 f.v
-- 很小被一口归零、误触撞零冻结/悬停结算。
-- v9.31：限幅前的理论扣速（studs/s，cWicoo 表值 × random）——撞击补偿必须用它，
-- 不能用限幅后的 reduction：低速阶段限幅把 red 压到 v*ratio（可能 <0.5），折算 lostKm
-- 后 round2 直接为 0，表现为"撞障碍 +0.00"。
-- 2026-11-13 最终撞击：当前速度 × 15% × 剩余级数系数（STS 0.60/0.80/1.00；SLS 0.40/0.60/0.80/1.00），夹 3%–15%
-- 剩余级数 = 当前模型还没掉的可撞级数（含当前级）
local function slowPct(f)
	local remaining = 1
	if f.stages and f.stageIdx then
		remaining = math.max(1, math.min(4, #f.stages - f.stageIdx + 1))
	end
	local model = f.modelId or 1
	local factors = Config.obstacleSlowFactorByModel and Config.obstacleSlowFactorByModel[model]
	local factor = (factors and factors[remaining]) or 1
	local pct = (Config.obstacleSlowPct or 0.15) * factor
	local cl = Config.obstacleSlowClamp or { min = 0.03, max = 0.15 }
	return math.clamp(pct, cl.min, cl.max)
end
local function rawObstacleReduction(f)
	-- 返回 studs/s 的理论扣速（补偿/日志用）；实际扣速 = 当前速度 × slowPct
	return round2((f.v or 0) * slowPct(f) * (Config.scaleStudsPerKm or 50))
end
local function cloudReduction(f)
	return rawObstacleReduction(f)
end
-- 埋点：按阶段统计撞击（1..5 阶段 × 硬/软），供发射表比对
local function bumpHit(f, stageIdx, soft)
	f.runHits = (f.runHits or 0) + 1
	local by = f.runHitsByStage
	if not by then by = { 0, 0, 0, 0, 0 }; f.runHitsByStage = by end
	local i = math.clamp(stageIdx or 1, 1, 5)
	by[i] = (by[i] or 0) + 1
	if soft then
		f.runSoftHits = (f.runSoftHits or 0) + 1
	else
		f.runHardHits = (f.runHardHits or 0) + 1
	end
end
-- 云朵命中（Touched 链路）：冷却 → 减速分支 → Notify → 护体
local function cloudHit(f, player, cloudModel)
	if f.t - f.lastHit <= OBSTACLE_HIT_CD then return end
	-- v5.3：护体期间跳过（CanTouch=false 已屏蔽物理触碰，此处双保险防 AABB/Touched 交错）
	local shieldSt = shieldStore[cloudModel]
	if shieldSt and shieldSt.protecting then return end
	f.lastHit = f.t
	f.lastHitPos = hitPos or f._dbgRocketPos
	local stageIdx = stageForHeight(f.height)
	bumpHit(f, stageIdx, true)
	f.v = math.max(0, f.v - reduction / (Config.scaleStudsPerKm or 100))
	-- v6.40：加速度已改理论公式（不掺碰撞），命中处无需再重置窗口历史/差分前值——
	-- 撞击只扣 f.v（速度 HUD 减速），加速度曲线由公式给出，不受碰撞影响。
	f._velHist = nil
	f._velHistT = nil
	f._physPrevVelSm = f._physVelSm
	-- v6.30 收尾判定：减速段末期（命中后速度 ≤ vMax×3%）不再开回升窗口——障碍堆里
	-- 0.8s 冷却 < 1.2s 窗口无缝续窗，结束判定被 hitSlow 豁免抑制 + 回升把 v 拉回小正值清计时，
	-- 飞行长时间不结束。收尾直接归零冻结，零速计时正常累计，flightEndDelay 后结算。
	-- v6.34：追加物理判据——物理真实速度也接近 0 才收尾冻结；物理仍在爬升（>PHYS_STOP_V）
	-- 说明火箭实际没到顶，若强行冻结会悬停提前结算（"到300就没了"），走 else 回升窗口继续飞
	if f.phase == "decel" and f.v <= (f.vMax or 100) * CLOSE_PHASE_V_RATIO and (f._physVelSm or 0) <= PHYS_STOP_V then
		f.hitSlowBaseV = 0
		f.hitSlowUntil = 0
		f.hitSlowReduction = reduction
		f.v = 0
		f.zeroForced = true
	else
		-- v5.2：记录可见减速窗口（公式每帧重置 f.v，仅扣一次视觉无感）
		f.hitSlowUntil = f.t + HIT_SLOW_TIME
		f.hitSlowReduction = reduction
		-- v5.5 修复：命中前有速度（hitSlowBaseV>0）时即使被扣到 0，也由 hitSlow 窗口内回升曲线恢复，
		--   不置 zeroForced 永久冻结（旧逻辑 f.v<=0 即冻结且全脚本无清除点 → 侧面反复命中后悬停卡死）
		-- v6.32：加速段（有燃料）撞障碍扣到 0 只是临时减速——绝不冻结，公式每帧重置 + 窗口回升会恢复；
		--   只有减速段（燃料耗尽）才允许 zeroForced 冻结走零速计时结算（用户红线：加速期间不结束飞行）
		if f.v <= 0 and f.hitSlowBaseV > 0 then
			f.zeroForced = false
		elseif f.v <= 0 then
			-- v6.34：物理真实速度也接近 0 才冻结——物理还在爬升时冻结会悬停提前结算（"到300就没了"）
			f.zeroForced = (f.phase == "decel" and (f._physVelSm or 0) <= PHYS_STOP_V)
		end
	end
	if DEBUG_HIT then
		fwarn(string.format("[RocketIncremental][HIT] Touched 命中 %s stage=%d reduction=%.2f v=%.2f", cloudModel.Name, stageIdx, reduction, f.v))
	end
	-- v5.4：reduction 单位 studs/s，换算成与 HUD speedMs 同口径的 m/s（studs/s→m/s ×(1000/scaleStudsPerKm)）后推送
	M.NotifyEvent:FireClient(player, { type = "hit", soft = true, cloud = true, reduction = reduction, reductionMs = round2(reduction * 1000 / (Config.scaleStudsPerKm or 100)) })
	-- v9.31：补偿按理论扣速折算（rawObstacleReduction）——限幅只影响实际扣速，
	-- 若用限幅后 reduction，低速撞障碍补偿会被压到 0（v9.31 修复前实测 +0.00）
	local comp = obstacleCoinReward(rawObstacleReduction(f), M.getProfile(player))
	f.obstacleMoney = (f.obstacleMoney or 0) + comp
	M.NotifyEvent:FireClient(player, { type = "obstacle_money", amount = comp, pos = f.lastHitPos })
	shieldCloud(cloudModel)
end
-- vSep：分离函数前置声明（定义在 applyAabbHit 之后，先声明供其引用）
local detachCurrentStage
-- AABB 命中（无 Hitbox 云朵 / Obstacles 下 Soft_/Hard_/Cloud_ 共用）：减速 + Notify + 云朵护体
local function applyAabbHit(player, f, inst, isSoft, applyShield, ignoreCd, hitPos)
	if not ignoreCd and f.t - f.lastHit <= OBSTACLE_HIT_CD then return end
	-- v5.3：护体期间该云已透明但检测盒仍在，跳过 AABB 重复命中（防撞"透明云"再扣速）
	local shieldSt = shieldStore[inst]
	if shieldSt and shieldSt.protecting then return end
	f.lastHit = f.t
	local stageIdx = stageForHeight(f.height)
	bumpHit(f, stageIdx, isSoft == true)
	local reduction = cloudReduction(f)   -- studs/s 绝对扣速（cWicoo 表值 × random），见函数注释
	-- v5.3：记录命中时刻公式速度，供窗口内平滑恢复（不再每帧重复扣减）
	f.hitSlowBaseV = f.v
	f.v = math.max(0, f.v - reduction / (Config.scaleStudsPerKm or 100))
	-- v6.40：加速度已改理论公式（不掺碰撞），命中处无需再重置窗口历史/差分前值——
	-- 撞击只扣 f.v（速度 HUD 减速），加速度曲线由公式给出，不受碰撞影响。
	f._velHist = nil
	f._velHistT = nil
	f._physPrevVelSm = f._physVelSm
	-- v6.30 收尾判定：同 cloudHit——减速段末期命中后速度 ≤ vMax×3% 直接归零冻结结算，
	-- 不开回升窗口，杜绝障碍堆里续窗抑制零速计时导致的"长时间不结束"
	-- v6.34：追加物理判据（同 cloudHit）——物理真实速度也接近 0 才收尾冻结，否则走回升窗口继续飞
	if f.phase == "decel" and f.v <= (f.vMax or 100) * CLOSE_PHASE_V_RATIO and (f._physVelSm or 0) <= PHYS_STOP_V then
		f.hitSlowBaseV = 0
		f.hitSlowUntil = 0
		f.hitSlowReduction = reduction
		f.v = 0
		f.zeroForced = true
	else
		-- v5.2：记录可见减速窗口
		f.hitSlowUntil = f.t + HIT_SLOW_TIME
		f.hitSlowReduction = reduction
		-- v5.5 修复：同 cloudHit——命中前有速度则不冻结，由 hitSlow 窗口回升（防侧面反复命中悬停卡死）
		-- v6.32：加速段（有燃料）撞障碍扣到 0 只是临时减速——绝不冻结（同 cloudHit 修复）
		if f.v <= 0 and f.hitSlowBaseV > 0 then
			f.zeroForced = false
		elseif f.v <= 0 then
			-- v6.34：物理真实速度也接近 0 才冻结——物理还在爬升时冻结会悬停提前结算（"到300就没了"）
			f.zeroForced = (f.phase == "decel" and (f._physVelSm or 0) <= PHYS_STOP_V)
		end
	end
	if DEBUG_HIT then
		fwarn(string.format("[RocketIncremental][HIT] AABB 命中 %s stage=%d reduction=%.2f v=%.2f rocketPos=(%.1f,%.1f,%.1f)", inst and inst.Name or "local", stageIdx, reduction, f.v, (f._dbgRocketPos and f._dbgRocketPos.X or 0), (f._dbgRocketPos and f._dbgRocketPos.Y or 0), (f._dbgRocketPos and f._dbgRocketPos.Z or 0)))
	end
	-- v5.4：reduction 单位 studs/s，换算成与 HUD speedMs 同口径的 m/s（×1000/scaleStudsPerKm）后推送
	M.NotifyEvent:FireClient(player, { type = "hit", soft = isSoft, hp = true, pos = f.lastHitPos, cloud = inst ~= nil and string.find(inst.Name, "Cloud", 1, true) ~= nil, reduction = reduction, reductionMs = round2(reduction * 1000 / (Config.scaleStudsPerKm or 100)) })
	-- v9.31：补偿按理论扣速折算（rawObstacleReduction）——限幅只影响实际扣速，
	-- 若用限幅后 reduction，低速撞障碍补偿会被压到 0（v9.31 修复前实测 +0.00）
	local comp = obstacleCoinReward(rawObstacleReduction(f), M.getProfile(player))
	f.obstacleMoney = (f.obstacleMoney or 0) + comp
	M.NotifyEvent:FireClient(player, { type = "obstacle_money", amount = comp })
	-- v5.3 修复：原条件 inst:IsA("Model") 导致 Part 云朵永不护体（用户云全是 Part 类型）
	if applyShield then
		shieldCloud(inst)
	end
	-- vSep：撞击计数——所有撞击正常扣速（上方已完成），每模块抗 STAGE_MAX_HITS 次后分离脱落
	f.stageHits = (f.stageHits or 0) + 1
	local _stageN = (f.stages and #f.stages) or 0
	-- 2026-11-12：血条按模型分开（STS 2/2，SLS 3/2/1）
	local _hp = Config.stageMaxHitsByModel and Config.stageMaxHitsByModel[f.modelId or 1]
	local _need = (_hp and _hp[f.stageIdx or 1]) or STAGE_MAX_HITS
	if f.stageIdx and f.stageIdx < math.max(_stageN, 1) and f.stageHits >= _need then
		detachCurrentStage(f, player)
	end
end
-- vFueltank：燃料罐障碍（Fueltank）命中 → 增加燃料时间（秒，与对应阶段扣速值一致）。
-- 不扣速、不计撞击分离次数、不触发云朵护体；共享 OBSTACLE_HIT_CD 冷却防连撞。
local function applyFueltankHit(player, f, ob, ignoreCd)
	local inst = ob and ob.inst
	-- 客户端权威命中：每个罐只上报一次（客户端已隐藏），不再用全局冷却吞第二个罐
	if not ignoreCd and f.t - (f.lastTankHit or -1) <= 0.25 then return end
	f.lastTankHit = f.t
	f.runTanks = (f.runTanks or 0) + 1
	local stageIdx = stageForHeight(f.height)
	local tankBy = f.runTanksByStage
	if not tankBy then tankBy = { 0, 0, 0, 0, 0 }; f.runTanksByStage = tankBy end
	tankBy[math.clamp(stageIdx or 1, 1, 5)] = (tankBy[math.clamp(stageIdx or 1, 1, 5)] or 0) + 1
	-- 2026-11-13：每罐 = 本局燃料时间的 12%，最低 1s
	local fuelMax0 = f.fuelTotalMax or f.fuelTime or 0
	-- 2026-11-30：罐子效果按当前模块衰减（一级 12%、二级 8%、三级 5%），压制后期罐子叠加
	local tankPct = (Config.fueltankFuelBonusPctByStage and Config.fueltankFuelBonusPctByStage[f.stageIdx or 1]) or Config.fueltankFuelBonusPct or 0.12
	local bonus = math.max(fuelMax0 * tankPct, Config.fueltankFuelBonusMin or 1.0)
	-- 以“剩余燃料”为基准补齐（命中时燃料已烧完也能生效），剩余量封顶在本局初始燃料时间。
	-- 2026-11-29：阶段不再回退——见下方“不打断当前阶段”。
	local fuelMax = f.fuelTotalMax or f.fuelTime or 0
	local remainOld = math.max(0, (f.fuelTime or 0) - f.t)
	local remainNew = math.min(remainOld + bonus, fuelMax)
	f.fuelTime = f.t + remainNew
	-- 2026-12-01：记录罐子实际补进去的燃料（封顶后），分离总预算要把这部分另加，不让罐子吃掉分离预算
	f.tankFuelAdded = (f.tankFuelAdded or 0) + math.max(0, remainNew - remainOld)
	-- 四段模式：燃料时间快照同步（T = 加速段总时长）
	-- 2026-11-29 修复：只延长加速截止时间，不再改 tauHa。
	-- 旧实现 tauHa += gained 会把加速高速段常值加速度 kv/tauHa 越吃越弱，吃罐后反而几乎不加速。
	if f.quadP then
		f.quadP.T = f.fuelTime
	end
	-- 吃罐 = 只加燃料时间：把燃烧截止时间往后推。曲线参数（a(v)、t0/tauHa、减速时长）
	-- 全部用本局初始燃料时长计算，不因吃罐改变。
	-- 若燃料已烧完（减速段），按旧规则重新点火：沿同一条加速曲线从当前速度继续，
	-- 截止后再次按同一条减速曲线下降。
	if remainNew > 0 then
		f.phase = "accel"
		f.zeroForced = false
		f._switchT = 0
		f.fallT = 0
		f.fallVel = 0
		f.zeroSpeedTimer = 0   -- 2026-11-30：最后时刻吃罐取消结束计时，不让它强制结算
		f._endHoldUntil = f.t + 1.0   -- 并 1s 内禁止结束，给补速/外扩留出表现时间
		-- 2026-12-01（用户拍板）：罐子补速目标 = min(临界速度, 本型号理论最大速度)。
		-- 理论最大速度低于临界速度的前期火箭，只补到自己的顶速，不跨出曲线定义域。
		local refill = Config.fueltankRefillSpeedKmS or 8
		local vTarget = math.min(refill, f.vMax or refill)
		if f.v < vTarget then
			f.v = vTarget
			-- 补速是瞬时台阶，清掉 HUD 加速度的 0.25s 差分历史，避免显示层冲出一个假的正加速度
			f._accHist = nil
		end
		-- 2026-12-01：只有真的达到临界速度才触发半径外扩；vMax<临界速度的前期火箭吃罐只到顶速，不外扩
		local scale = Config.scaleStudsPerKm or 50
		local gate = (Config.radius and Config.radius.expandSpeedStuds) or 400
		if f.v * scale >= gate then
			f._radiusHoldUntil = f.t + ((Config.radius and Config.radius.transSeconds) or 2.5)
		end
	end
	M.NotifyEvent:FireClient(player, {
		type = "fueltank",
		amount = remainNew - remainOld,
		fuelTime = f.fuelTime,
		fuelTotal = fuelMax,   -- 分母恒为本局初始燃料时间（用户要求：不能超出最开始的上限）
		fuelLeft = remainNew,
		pos = ob and ob.pos,
	})
	-- vFueltank3：命中后隐藏 + 延迟重生（不再 Destroy 一次性消耗），重生后重新参与检测
	if inst and ob then
		ob.active = false
		dfprint("[Fueltank] HIT hide " .. tostring(ob.name))
		-- vFueltank4：记录每个零件**原始透明度**再置 1。旧实现重生时一律写 0，
		-- 会把 Hitbox（原本 Transparency=1）刷成可见方块，看着像"刷新坏了"
		local hidden = {}
		local function hideObj(d)
			hidden[#hidden + 1] = { obj = d, t = d.Transparency }
			d.Transparency = 1
		end
		for _, d in ipairs(inst:GetDescendants()) do
			if d:IsA("BasePart") then
				hideObj(d)
			-- v42 修复：贴图（Decal/Texture）有**自己的 Transparency**，不跟着零件透明度走。
			-- 只把零件置透明时，油箱上那个 Decal 还悬在空中（用户：油箱消失时还有个 decal 在）
			elseif d:IsA("Decal") or d:IsA("Texture") then
				hideObj(d)
			end
		end
		if inst:IsA("BasePart") then hideObj(inst) end
		local respawn = Config.fueltankRespawnTime or 15
		task.delay(respawn, function()
			if not ob.inst or not ob.inst.Parent then return end
			ob.active = true
			dfprint("[Fueltank] RESPAWN " .. tostring(ob.name))
			for _, h in ipairs(hidden) do
				pcall(function() if h.obj and h.obj.Parent then h.obj.Transparency = h.t end end)
			end
		end)
	end
end

-- ==================== v46：障碍类型分派表（数据驱动） ====================
-- 加新类型 = Config.obstacleTypes 加一行映射 + 这里加一个 kind（带 hit / tick）。
-- 检测循环只负责“几何命中 + 冷却”，具体效果全部在 handler 里，不再写 if/else 链。

-- 软碰撞（云朵）：**正常扣速度**（同 cloudHit 扣速：studs/s 绝对扣速 + 平滑回升窗口），
-- 保留护体（隐藏 3s）与 turbulence 镜头颠簸；不计分离次数（软碰撞不拆火箭）。
local function applySoftHit(player, f, ob)
	local inst = ob and ob.inst
	if not inst then return end
	local shieldSt = shieldStore[inst]
	if shieldSt and shieldSt.protecting then return end
	f.lastHit = f.t   -- 冷却由分派表统一判定，这里只记账
	local stageIdx = stageForHeight(f.height)
	bumpHit(f, stageIdx, true)
	-- v54（用户拍板）：云**正常扣速度**——与 cloudHit 同款扣速逻辑
	local reduction = cloudReduction(f)   -- studs/s 绝对扣速（cWicoo 表值 × random），见函数注释
	f.hitSlowBaseV = f.v
	f.v = math.max(0, f.v - reduction / (Config.scaleStudsPerKm or 100))
	f._velHist = nil
	f._velHistT = nil
	f._physPrevVelSm = f._physVelSm
	-- v6.30/6.34 收尾判定：同 cloudHit——减速段末期速度≤vMax×3%且物理接近 0 直接归零冻结，
	-- 否则走 hitSlow 回升窗口继续飞
	if f.phase == "decel" and f.v <= (f.vMax or 100) * CLOSE_PHASE_V_RATIO and (f._physVelSm or 0) <= PHYS_STOP_V then
		f.hitSlowBaseV = 0
		f.hitSlowUntil = 0
		f.hitSlowReduction = reduction
		f.v = 0
		f.zeroForced = true
	else
		f.hitSlowUntil = f.t + HIT_SLOW_TIME
		f.hitSlowReduction = reduction
		if f.v <= 0 and f.hitSlowBaseV > 0 then
			f.zeroForced = false
		elseif f.v <= 0 then
			f.zeroForced = (f.phase == "decel" and (f._physVelSm or 0) <= PHYS_STOP_V)
		end
	end
	if DEBUG_HIT then
		fwarn(string.format("[RocketIncremental][HIT] soft 命中 %s reduction=%.2f v=%.2f", inst.Name, reduction, f.v))
	end
	-- 镜头颠簸反馈（客户端 CameraShake 承接，横向为主、弱于起飞、可叠加刷新）+ 云朵护体
	-- vFix：软碰撞（撞云）也要推送扣速数值——客户端 UI 的 turbulence 分支读取 reductionMs 显示减速量
	M.NotifyEvent:FireClient(player, { type = "turbulence", soft = true, cloud = true, reduction = reduction, reductionMs = round2(reduction * 1000 / (Config.scaleStudsPerKm or 100)) })
	shieldCloud(inst)
end

local OBSTACLE_KINDS = {
	hard = {
		cooldown = OBSTACLE_HIT_CD,
		hit = function(player, f, ob) applyAabbHit(player, f, ob.inst, false, true) end,  -- v56：硬障碍撞后护体消失（透明+无碰撞 3 秒）
	},
	soft = {
		cooldown = (OBSTACLE_KIND_CFG.soft and OBSTACLE_KIND_CFG.soft.cooldown) or 0.5,
		hit = function(player, f, ob) applySoftHit(player, f, ob) end,
	},
	fuel = {
		cooldown = OBSTACLE_HIT_CD,
		hit = function(player, f, ob) applyFueltankHit(player, f, ob) end,
	},
	field = {
		continuous = true,   -- 区域磁场：每帧在盒内就持续减速，没有冷却
		tick = function(player, f, ob, dt)
			f.v = math.max(0, f.v - (ob.decay or 1) * dt / (Config.scaleStudsPerKm or 100))
			if f.v <= 0 and f.phase == "decel" and (f._physVelSm or 0) <= PHYS_STOP_V then f.zeroForced = true end
		end,
	},
}
-- 2026-11-30：障碍地形改客户端本地生成后，命中由客户端上报「类型」。
-- 服务端不再持有障碍实例，只按类型走同一套效果（冷却/护体/扣速/吃罐）。
if M.HitEvent then
	M.HitEvent.OnServerEvent:Connect(function(player, kind, pos)
		local profile = M.profiles and M.profiles[player]
		local f = profile and profile.flying
		if not f or not f.clientDrive or f.testMode then return end
		if tostring(kind) == "fuel" then
			applyFueltankHit(player, f, { kind = "fuel", active = true, pos = pos }, true)
		else
			applyAabbHit(player, f, nil, false, false, true, pos)
		end
	end)
end
-- ==================== vSep：多级撞击分离 ==================== 
-- 规则（用户定案）：所有撞击正常扣速；每模块（Stage1/2/3）只能抗 STAGE_MAX_HITS=2 次撞击，
-- 第 2 次撞击后该模块分离脱落（慢飘下落、落地删除、不再参与障碍检测），检测盒切换为下一模块；
-- Stage4 永不分离，只扣速。分离按模块计一次（分离后剩余段重新计数）。
-- v38：动态收集火箭的 Stage 子 Model（按编号排序）——不同火箭种类段数不同，不能写死 4 段。
-- 命名规则：Model 下直接挂 Stage1/Stage2/... （顺序任意，按数字排序）；最后一段永不分离。
-- v38：对**全 Anchored** 的 Model 做手动 PivotTo。
-- ⚠️ 实测：Model:PivotTo() 对全 Anchored 模型是 **no-op**（delta=0，火箭/分离段卡住不动），
-- 必须逐零件设 CFrame 才生效（实测 perPart delta=50 ✓）。
-- v38：纯平移一个 Model（逐零件 CFrame + Vector3，实测对 Anchored 零件有效）。
local function translateModel(model, offset)
	if not model then return end
	for _, d in ipairs(model:GetDescendants()) do
		if d:IsA("BasePart") then
			pcall(function() d.CFrame = d.CFrame + offset end)
		end
	end
end

local function moveModelCFrame(model, targetPivot)
	if not model then return end
	local ok, cur = pcall(function() return model:GetPivot() end)
	if not ok then return end
	local delta = targetPivot * cur:Inverse()
	for _, d in ipairs(model:GetDescendants()) do
		if d:IsA("BasePart") then
			pcall(function() d.CFrame = delta * d.CFrame end)
		end
	end
end

local function collectStages(rocket)
	local list = {}
	if not rocket then return list end
	for _, c in ipairs(rocket:GetChildren()) do
		if c:IsA("Model") then
			local n = tonumber(c.Name:match("^Stage(%d+)$"))
			if n then table.insert(list, { n = n, model = c }) end
		end
	end
	table.sort(list, function(a, b) return a.n < b.n end)
	local out = {}
	for i, it in ipairs(list) do out[i] = it.model end
	return out
end
local STAGE_NAMES = { "Stage1", "Stage2", "Stage3", "Stage4" }
-- 分离段下落更新：慢飘加速度积分 → Anchored 手动 PivotTo 下移（装饰件，可控慢飘）。
-- 独立 Heartbeat 驱动（见下方 Connect），不随飞行 f 生命周期停止——飞行结束后分离段继续下落至落地删除
-- v40：分离段加速度——直接用**减速段**的 a(v) 曲线（与火箭减速同源，分离段=没推力的火箭）。
-- 四段模式：高速段 a=-kv/tauHd（直线），慢飘段 a=-(d/tauL)·GATE^(1/d)·v^(1-1/d)；
-- 两段模式：a=-(d/(T·coeff))·vFuelEnd^(1/d)·v^(1-1/d)。返回 studs/s²（负值=减速）。
local function stageDecelAccelStud(fs, speedStuds)
	local scale = fs.scale or 100
	local vKm = math.max(speedStuds / scale, 1e-6)
	local dExp = fs.decelExp or 1.2
	if fs.gate and fs.kv and fs.tauHd and fs.tauHd > 0 then
		if vKm > fs.gate then
			return -(fs.kv / fs.tauHd) * scale
		end
		local tauL = math.max(fs.tauL or 1, 0.05)
		return -(dExp / tauL) * (fs.gate ^ (1 / dExp)) * (vKm ^ (1 - 1 / dExp)) * scale
	end
	local Tdec = math.max((fs.fuelTime or 3) * (fs.decelCoeff or 1), 0.1)
	local vEnd = math.max(fs.vFuelEnd or 0, 1e-4)
	return -(dExp / Tdec) * (vEnd ^ (1 / dExp)) * (vKm ^ (1 - 1 / dExp)) * scale
end
local function updateFallingStages(dt)
	if not fallingStages or #fallingStages == 0 then return end
	for i = #fallingStages, 1, -1 do
		local fs = fallingStages[i]
		if not fs or not fs.model or not fs.model.Parent then
			table.remove(fallingStages, i)
			continue
		end
		fs.vx = fs.vx or 0
		fs.vz = fs.vz or 0
		fs.vy = fs.vy or 0
		local speed = math.sqrt(fs.vx * fs.vx + fs.vy * fs.vy + fs.vz * fs.vz)
		if not fs.gravityMode and speed > STAGE_FALL_SWITCH_V then
			-- 速度按减速曲线衰减（方向不变，只减模长）：分离段看起来就像“熄火后按减速段掉速”
			local aStud = stageDecelAccelStud(fs, speed)
			local newSpeed = math.max(0, speed + aStud * dt)
			local k = (speed > 1e-6) and (newSpeed / speed) or 0
			fs.vx = fs.vx * k
			fs.vy = fs.vy * k
			fs.vz = fs.vz * k
		else
			-- 曲线把速度收到接近 0 后，转**慢速**自然下落（STAGE_FALL_ACCEL 很小，不是砸下去）
			fs.gravityMode = true
			fs.vx = fs.vx * 0.995
			fs.vz = fs.vz * 0.995
			fs.vy = fs.vy - STAGE_FALL_ACCEL * dt
		end
		-- 落地判定：包围盒底部到地
		local okBox, bcf, bsz = pcall(function() return fs.model:GetBoundingBox() end)
		if okBox and bcf and bsz and (bcf.Position.Y - bsz.Y * 0.5) <= STAGE_GROUND_Y then
			-- 不 Destroy：只脱离 DataModel（视觉上落地消失），归位时重新挂回火箭
			pcall(function() fs.model.Parent = nil end)
			table.remove(fallingStages, i)
			continue
		end
		-- 不锚定：把速度写回每个零件，位置交给物理积分（客户端渲染连续，不会因为
		-- “锚定 CFrame 直贴”而出现向上闪跳/穿模）
		local v = Vector3.new(fs.vx, fs.vy, fs.vz)
		for _, d in ipairs(fs.model:GetDescendants()) do
			if d:IsA("BasePart") then
				pcall(function()
					if d.Anchored then d.Anchored = false end
					d.AssemblyLinearVelocity = v
				end)
			end
		end
	end
end
-- vSep：分离段独立心跳（与推进循环分开，飞行结束后仍驱动分离段下坠至落地删除）
RunService.Heartbeat:Connect(function(dt)
	pcall(function() updateFallingStages(dt) end)
end)
-- 执行当前模块分离：拆焊 → 移出火箭 → 全部件锚定 → 记录慢飘下落 → 切换检测盒与 PrimaryPart
detachCurrentStage = function(f, player)
	if not f or not f.rocket then return false end
	-- v38：段列表动态化（任意段数），最后一段永不分离
	local stages = f.stages
	if not stages or #stages == 0 then
		stages = collectStages(f.rocket)
		f.stages = stages
	end
	local idx = f.stageIdx or 1
	if idx >= #stages then return false end   -- 最后一段永不分离
	local stageModel = stages[idx]
	if not stageModel or not stageModel:IsA("Model") or not stageModel.Parent then return false end
	-- 1) 拆除该模块的火箭级飞行焊（WeldConstraint：Part1 属于该模块的）
	local st = flightPhysicsStates[f.rocket]
	if st and st.welds then
		for i = #st.welds, 1, -1 do
			local w = st.welds[i]
			if w and w.Parent and w.Part1 and w.Part1:IsDescendantOf(stageModel) then
				pcall(function() w:Destroy() end)
				table.remove(st.welds, i)
			end
		end
	end
	-- 2) 先取剩余第一段（下一模块）主件；不存在则放弃本次分离（防半分离散架）
	local nextStage = stages[idx + 1]
	local newPp = nextStage and (nextStage.PrimaryPart or nextStage:FindFirstChildWhichIsA("BasePart"))
	if not newPp then return false end
	-- 3) 防剩余段被焊拽散/拽走：所有焊的 Part0 若属于被分离模块（主件在分离段里），
	--    一律切换到新主件；火箭 PrimaryPart 指向被分离模块时一并切换（模板未设时 nil 跳过）
	if st and st.welds then
		for _, w in ipairs(st.welds) do
			if w and w.Parent then
				local p0 = w.Part0
				if p0 and p0:IsDescendantOf(stageModel) then
					pcall(function() w.Part0 = newPp end)
				end
			end
		end
	end
	if f.rocket.PrimaryPart and f.rocket.PrimaryPart:IsDescendantOf(stageModel) then
		f.rocket.PrimaryPart = newPp
	end
	-- 4) 先记录归位信息（该段相对火箭 pivot 的偏移，含旋转），再锚定 + 移出火箭
	-- ⚠️ v38 关键修复：分离段必须有自己的 PrimaryPart！否则 Model:GetPivot() 返回 WorldPivot
	-- （往往是原点 0,0,0）→ ① 落地判定 `pivot.Y <= 0` 立即成立 → 分离段“直接消失”；
	-- ② relCF 按原点算 → 归位时段的位置全错。
	if not (stageModel.PrimaryPart and stageModel.PrimaryPart:IsA("BasePart")) then
		local firstPart = stageModel:FindFirstChildWhichIsA("BasePart", true)
		if firstPart then stageModel.PrimaryPart = firstPart end
	end
	local rpNow = f.rocket:GetPivot()
	local relCF = rpNow:ToObjectSpace(stageModel:GetPivot())
	-- v40（用户拍板）：只拆**跨段**连接件（一端在本段、一端在箭体其余部分），段内连接保留。
	-- 旧实现把段内焊也全删了，这一段就散成互不相连的零件；保留后它是一整个刚体，下落时不会散架。
	local collideSaved = {}
	for _, d in ipairs(stageModel:GetDescendants()) do
		if d:IsA("BasePart") then
			collideSaved[d] = d.CanCollide
		end
	end
	local function jointCrosses(j)
		local p0, p1 = j.Part0, j.Part1
		if not p0 or not p1 then return true end
		local in0 = p0:IsDescendantOf(stageModel)
		local in1 = p1:IsDescendantOf(stageModel)
		return in0 ~= in1
	end
	for _, d in ipairs(stageModel:GetDescendants()) do
		if d:IsA("Weld") or d:IsA("WeldConstraint") or d:IsA("Motor6D") or d:IsA("Snap") then
			if jointCrosses(d) then pcall(function() d:Destroy() end) end
		end
	end
	-- v40（用户拍板）：**不再锚定**。锚定会把这一段从"物理平滑渲染"切到"锚定 CFrame 直贴"，
	-- 分离瞬间看起来就是向上闪一下（复制延迟补偿）并和箭体穿模。改为保留为自由刚体，
	-- 每帧由服务端写 AssemblyLinearVelocity 驱动：客户端本地物理连续，不闪跳也不穿模。
	for _, d in ipairs(stageModel:GetDescendants()) do
		if d:IsA("BasePart") then
			pcall(function()
				d.Anchored = false
				d.CanCollide = false
				d.CanTouch = false
			end)
		end
	end
	-- v41：记录每个零件相对参照件（CameraAnchor）的局部 CFrame。归位时按**绝对位姿**还原，
	-- 不再用“增量平移 + 旋转”（段内焊保留、零件未锚定时，逐零件写 CFrame 会把整块装配体
	-- 重复拖动 N 次 → 最终位置偏移，表现为“模型错位、内部结构露出来”）
	local anchorRef = f.rocket:FindFirstChild("CameraAnchor")
	if not (anchorRef and anchorRef:IsA("BasePart")) then anchorRef = f.rocket.PrimaryPart end
	if not (anchorRef and anchorRef:IsA("BasePart")) then anchorRef = nil end
	local anchorCF0 = anchorRef and anchorRef.CFrame or f.rocket:GetPivot()
	local localCFs = {}
	for _, d in ipairs(stageModel:GetDescendants()) do
		if d:IsA("BasePart") then localCFs[d] = anchorCF0:ToObjectSpace(d.CFrame) end
	end
	detachedStages[f.rocket] = detachedStages[f.rocket] or {}
	table.insert(detachedStages[f.rocket], { model = stageModel, relCF = relCF, idx = idx, collide = collideSaved, anchor = anchorRef, localCFs = localCFs })
	-- 移出火箭前先保证火箭主件不在这一段里（否则 rocket.PrimaryPart 指向 workspace 里的件，
	-- 之后 GetPivot/速度驱动全部错乱）
	local rocketPP = f.rocket.PrimaryPart
	if not rocketPP or not rocketPP.Parent or rocketPP:IsDescendantOf(stageModel) then
		local camA = f.rocket:FindFirstChild("CameraAnchor")
		f.rocket.PrimaryPart = (camA and camA:IsA("BasePart")) and camA or newPp
	end
	stageModel.Parent = workspace
	-- v75：分离后用「剩余箭体自身坐标系」重算几何中心（不受飞行姿态/世界旋转/倾斜影响）。
	-- 逐零件 8 角点投影到当前主件局部空间取 AABB 中心；客户端相机用 pv.CFrame * offset。
	do
		local rk = f.rocket
		local pp = rk and rk.PrimaryPart
		if pp and pp:IsA("BasePart") then
			local inv = pp.CFrame:Inverse()
			local minV, maxV
			for _, d in ipairs(rk:GetDescendants()) do
				if d:IsA("BasePart") and d.Name ~= "CameraAnchor" then
					local relCF, sz = inv * d.CFrame, d.Size
					for xi = -1, 1, 2 do
						for yi = -1, 1, 2 do
							for zi = -1, 1, 2 do
								local w = relCF * Vector3.new(sz.X * 0.5 * xi, sz.Y * 0.5 * yi, sz.Z * 0.5 * zi)
								if not minV then
									minV, maxV = w, w
								else
									minV = Vector3.new(math.min(minV.X, w.X), math.min(minV.Y, w.Y), math.min(minV.Z, w.Z))
									maxV = Vector3.new(math.max(maxV.X, w.X), math.max(maxV.Y, w.Y), math.max(maxV.Z, w.Z))
								end
							end
						end
					end
				end
			end
			if minV and maxV then
				rk:SetAttribute("CameraCenterOffset", (minV + maxV) * 0.5)
			end
		end
	end
	-- v40（用户拍板）：初速度 = **分离瞬间火箭的实际速度**，方向与火箭飞行相反（火箭向上/切向飞 →
	-- 这一段向下/反向甩出）。不再乘 0.8 也不限 300——用户要求“最开始的速度就是分离时的速度”。
	local inheritV = Vector3.new()
	local pvNow = f.rocket.PrimaryPart
	if pvNow then
		inheritV = -pvNow.AssemblyLinearVelocity
		if inheritV.Magnitude > STAGE_MAX_INHERIT then
			inheritV = inheritV.Unit * STAGE_MAX_INHERIT
		end
	end
	-- 立即写一次速度：分离当下就是“反向速度”，不等下一帧，客户端不会看到它先跟一帧
	for _, d in ipairs(stageModel:GetDescendants()) do
		if d:IsA("BasePart") then
			pcall(function()
				d:SetNetworkOwner(nil)   -- 服务端权威，客户端只渲染，不做本地物理预测
				d.AssemblyLinearVelocity = inheritV
				d.AssemblyAngularVelocity = Vector3.new()
			end)
		end
	end
	local qp = f.quadP
	fallingStages[#fallingStages + 1] = {
		model = stageModel, rocket = f.rocket,
		vx = inheritV.X, vy = inheritV.Y, vz = inheritV.Z,
		-- 加速度参数：直接用**减速段**的速度/加速度曲线（四段模式取减速两段的分段参数）
		scale = Config.scaleStudsPerKm or 100,
		decelExp = (f.mc and f.mc.d) or 0.8,
		decelCoeff = (f.mc and f.mc.c) or 1.1,
		fuelTime = f.fuelTime or 3,
		vFuelEnd = f.vFuelEnd or f.vMax or 0,
		gate = qp and qp.GATE or nil,
		kv = qp and qp.kv or nil,
		tauHd = qp and qp.tauHd or nil,
		tauL = qp and qp.tauL or nil,
	}
	-- v41（用户拍板）：分离段的**下落表现交给客户端**——服务端仍驱动权威位置（落地判定/归位/
	-- 其他玩家可见），但本机客户端会克隆一份视觉替身本地积分，彻底避开网络抖动导致的
	-- “掉下去又闪回来”。广播里带全同样的曲线参数，两边用同一套公式。
	if M.RocketVisualEvent then
		pcall(function()
			M.RocketVisualEvent:FireAllClients({
				kind = "stage_detach",
				stage = stageModel,
				rocket = f.rocket,
				vx = inheritV.X, vy = inheritV.Y, vz = inheritV.Z,
				scale = Config.scaleStudsPerKm or 100,
				decelExp = (f.mc and f.mc.d) or 0.8,
				decelCoeff = (f.mc and f.mc.c) or 1.1,
				fuelTime = f.fuelTime or 3,
				vFuelEnd = f.vFuelEnd or f.vMax or 0,
				gate = qp and qp.GATE or nil,
				kv = qp and qp.kv or nil,
				tauHd = qp and qp.tauHd or nil,
				tauL = qp and qp.tauL or nil,
				fallAccel = STAGE_FALL_ACCEL,
				switchV = STAGE_FALL_SWITCH_V,
			})
		end)
	end
	-- 5) 切换当前模块：检测体下帧用剩余模块重算（清圆柱缓存），撞击计数清零
	-- 2026-11-30：分级燃料（折中）——分离后新模块获得自己的一段燃料预算（总预算拆分+分离奖励）
	do
		local fsCfg = Config.fuelStages
		if fsCfg then
			local shares = fsCfg.sharesByModel and fsCfg.sharesByModel[f.modelId or 1]
			local share = shares and shares[idx + 1]
			local T = f.fuelTotalMax or f.fuelTime or 0
			if share and T > 0 then
				-- 2026-11-30（用户要求）：分离必加燃料——本局燃料时间×该级占比 + 分离奖励
				local bonus = fsCfg.separateBonus or 0
				local add = T * share + bonus
				-- 2026-12-01（用户拍板）：分离给的燃料直接替换当前剩余，不叠加
				local remainBefore = math.max(0, (f.fuelTime or 0) - f.t)
				-- 总预算封顶：总燃烧 ≤ T + bonus×分离次数 + 罐子补给；新级拿 min(该级预算, 剩余总预算)
				local totalBudget = T + bonus * idx + (f.tankFuelAdded or 0)
				local burned = f.fuelBurned or 0
				local left = math.max(0, totalBudget - burned)
				local newRemain = math.min(add, left)
				if newRemain > 0.01 then
					-- 2026-11-30（用户拍板）：分离只加燃料时间，不抢速度、不改相位、不触发外扩
					f.fuelTime = f.t + newRemain
					if f.quadP then f.quadP.T = f.fuelTime end
					dfprint(string.format("[SEP] idx=%d t=%.2f v=%.3f vMax=%.3f quad=%s remainBefore=%.2f totalBudget=%.2f burned=%.2f left=%.2f newRemain=%.2f fuelTime=%.2f", idx, f.t, f.v or 0, f.vMax or 0, tostring(f.quad), remainBefore, totalBudget, burned, left, newRemain, f.fuelTime))
					-- 但“有新燃料”必须能烧：燃料烧完进入减速/下坠后分离，要恢复燃烧段（不补速度到临界）
					f.phase = "accel"
					f.zeroForced = false
					f.fallT = 0
					f.fallVel = 0
					f._accHist = nil
				end
			end
		end
	end
	f.stageIdx = idx + 1
	f.stageHits = 0
	-- 2026-11-30：分离后 1s 内禁止结束（最后一刻撞击分离不生效的修复）
	f._endHoldUntil = (f.t or 0) + 1.0
	f._cylR = nil
	f._cylOffY = nil
	f._cylH = nil
	f._centerOff = nil
	f._boxSize = nil
	f._rShapeKind = nil
	f._rocketBoxes = nil
	dfprint(string.format("[RocketIncremental][SEP] 模块 %s 分离，当前模块切换为 %s", stageModel.Name, tostring(stages[idx + 1] and stages[idx + 1].Name or "无")))
	if M.NotifyEvent and player then
		pcall(function()
			M.NotifyEvent:FireClient(player, { type = "stage_separate", stage = idx, nextStage = f.stageIdx })
		end)
	end
	return true
end
-- v36：归位前把分离出去的模块挂回火箭并恢复原相对位置（否则飞一次少一段，火箭永远回不到原样）
M.restoreDetachedStages = function(rocket)
	if not rocket then return end
	local list = detachedStages[rocket]
	if not list then return end
	-- 先停掉该火箭还在下落的段，防止归位后又被拽下去
	for i = #fallingStages, 1, -1 do
		local fs = fallingStages[i]
		if fs and fs.rocket == rocket then table.remove(fallingStages, i) end
	end
	for _, item in ipairs(list) do
		local mdl = item.model
		if mdl then
			pcall(function()
				mdl.Parent = rocket
				-- v41 关键修复：**先全部锚定，再逐零件写绝对 CFrame**。
				-- 旧实现先 translateModel + 旋转、最后才锚定：分离段现在保留了段内焊，
				-- 未锚定时写一个零件的 CFrame 会把整块焊接装配体一起拖动，
				-- 逐零件再拖 N 次 → 最终位置偏移（用户看到“模型错位、内部结构露出来”）。
				-- 锚定后零件互相独立，逐零件设绝对位姿才是确定的。
				local parts = {}
				for _, d in ipairs(mdl:GetDescendants()) do
					if d:IsA("BasePart") then
						parts[#parts + 1] = d
						pcall(function() d.Anchored = true end)
					end
				end
				-- 基准：分离时记录的参照件（CameraAnchor）当前 CFrame
				local anchorCF
				if item.anchor and item.anchor.Parent then
					anchorCF = item.anchor.CFrame
					else
					anchorCF = rocket:GetPivot()
				end
				if item.localCFs then
					for _, d in ipairs(parts) do
						local lcf = item.localCFs[d]
						if lcf then pcall(function() d.CFrame = anchorCF * lcf end) end
					end
				else
					-- 兼容旧记录（无 localCFs）：退回相对 pivot 的平移 + 旋转
					local target = rocket:GetPivot() * item.relCF
					local cur = mdl:GetPivot()
					local off = target.Position - cur.Position
					local rotDelta = target.Rotation * cur.Rotation:Inverse()
					local piv = target.Position
					for _, d in ipairs(parts) do
						pcall(function() d.CFrame = rotDelta * (d.CFrame + off - piv) + piv end)
					end
				end
				for _, d in ipairs(parts) do
					pcall(function()
						local c = item.collide and item.collide[d]
						d.CanCollide = (c ~= nil) and c or true
					end)
				end
			end)
		end
	end
	detachedStages[rocket] = nil
	-- v74：段全部挂回后，视觉中心回到几何中心锚点
	pcall(function() rocket:SetAttribute("CameraCenterOffset", Vector3.zero) end)
end
-- 手动障碍检测已保留：workspace.Obstacles 下 Soft_/Hard_/Field_/Cloud_ 障碍由推进循环 AABB 检测；
-- 云朵自动扫描绑定（bindUserCloud/scanUserClouds/ensureCloudWatch）已移除，不再自动绑定 Clouds 文件夹。
-- ==================== 飞行收尾（finally 语义） ====================
-- 飞行结束移除尾迹（RocketTrail + Attachment）
local function removeRocketTrail(rocket)
	if not rocket then return end
	pcall(function()
		for _, d in ipairs(rocket:GetDescendants()) do
			if d.Name == "RocketTrail" or d.Name == "RocketTrailA" or d.Name == "RocketTrailB" then
				d:Destroy()
			end
		end
	end)
end
-- 重生倍率：按玩家重生次数取经验/收益倍率（游戏数据 6cPlGU；重生 0 次 = 1 倍）
local function rebirthExpMult(profile)
	local rb = Config.rebirth
	if not (rb and rb.expMult) then return 1 end
	local idx = math.min((profile.rebirths or 0) + 1, #rb.expMult)
	return rb.expMult[idx] or 1
end
local function rebirthCoinMult(profile)
	local rb = Config.rebirth
	if not (rb and rb.coinMult) then return 1 end
	local idx = math.min((profile.rebirths or 0) + 1, #rb.coinMult)
	return rb.coinMult[idx] or 1
end
-- 飞行收尾（finally 语义）：无论结算成功与否都执行——恢复角色、火箭归位、Prompt 恢复、清 boardedRocket
local function cleanupFlight(player, profile, rocket, skipHome)
	pcall(function() player.ReplicationFocus = nil end)   -- vN：飞行收尾恢复复制焦点（回角色/默认）
	-- 2026-12-01：每一步独立 pcall——物理拆除/尾迹异常不能阻断恢复角色，避免角色永久隐藏、WalkSpeed=0
	pcall(function() disengageRocketPhysics(rocket) end)
	pcall(function() removeRocketTrail(rocket) end)
	profile.flying = nil
	pcall(function() callScene("restoreCharacter", player) end)
	pcall(function() callScene("setSeatInteractable", rocket, true) end)
	if rocket and not skipHome then
		if stateOf(rocket) then
			pcall(function() callScene("resetRocketToHome", rocket) end)
		elseif not callScene("resetRocketToHome", rocket) then
			pcall(function() callScene("setRocketPromptEnabled", rocket, true) end)
		end
	end
	profile.boardedRocket = nil
end
local function endFlight(player, profile, finalHeight)
	local runF = profile.flying
	local rocket = (profile.flying and profile.flying.rocket) or profile.boardedRocket
	local coin, exp, leveled = 0, 0, false
	local _endTest = profile.flying and profile.flying.testMode
	local ok, err = true, nil
	if not _endTest then
		ok, err = pcall(function()
		local _, st = stageForHeight(finalHeight)
		-- 阶段推进门槛：到达阶段末需拥有对应型号火箭（游戏数据表"到此时型号"）
		if profile.rocketId < st.rocket then
			M.NotifyEvent:FireClient(player, { type = "need_rocket", need = st.rocket })
		end
		-- 结算：金币/经验（映射显示距离；收益保留两位小数，不再 floor 取整）
		-- v3 修复：理论高 0.9987km 显示为"1.0km"，若直接 floor(finalHeight) 会得 0，导致金币/经验永远不涨、无法升级
		local distKm = math.floor(finalHeight * 100 + 0.5) / 100
		local totalCoin = round2(distKm * Config.coinPerDistance * rebirthCoinMult(profile))
		local totalExp = round2(distKm * Config.expPerDistance * rebirthExpMult(profile))
		-- v3.5：实时到账已把推进帧内收益累进 profile.money/profile.exp；结算不再重复累加，
		-- 只补最后一帧高度与最终结算高度之间的差额（max(0, 差额) 保证不回收、不重复）
		local f = profile.flying
		local creditedMoney = (f and f.creditedMoney) or 0
		local creditedExp = (f and f.creditedExp) or 0
		local obstacleCoin = (f and f.obstacleMoney) or 0   -- v6.31：撞击障碍累计奖励（并入结算一次性入账）
		local diffExp = math.max(0, totalExp - creditedExp)
		-- v9：飞行中未实时入账 money，结算一次性把整段应得入账（不用 diff 补差额，避免漏入账）
		if totalCoin > 0 then profile.money += totalCoin end
		-- v6.31：撞击障碍奖励同样结算时一次性入账
		if obstacleCoin > 0 then profile.money += obstacleCoin end
		Analytics.logCoinsEarned(player, (totalCoin or 0) + (obstacleCoin or 0), profile.money)
		if diffExp > 0 then profile.exp += diffExp end
		leveled = M.checkLevelUp(profile)
		-- 2026-12-01（用户拍板）：只有手动重生，不再自动重生（达到等级后由玩家点重生）
		-- 结算展示口径与 HUD 一致：累计应到账（实时入账累计 / 最终计算取大，防最后一帧差）
		coin = math.max(totalCoin, creditedMoney) + obstacleCoin
		exp = math.max(totalExp, creditedExp)
		if finalHeight > profile.bestHeight then
			profile.bestHeight = finalHeight
			profile.bestLine = finalHeight
		end
		-- v7.7：累计统计（信息牌展示用，跨重生不清零）
		profile.totalFlights = (profile.totalFlights or 0) + 1
		profile.totalHeight = (profile.totalHeight or 0) + distKm
		profile.totalCoins = (profile.totalCoins or 0) + totalCoin + obstacleCoin
		-- v7.8：累计燃料消耗（吨）= 实际燃烧秒数（≤燃料持续秒，燃料耗尽后的滑行段不计）× 每秒消耗率(kg) / 1000；跨重生不清零
		local flightSec = f and f.t or 0
		local fuelSec = (M.fuelTimeAt and M.fuelTimeAt(profile.fuelId)) or flightSec
		local burnedSec = math.min(flightSec, fuelSec or flightSec)
		profile.totalFuelUsed = (profile.totalFuelUsed or 0) + burnedSec * (Config.fuelBurnRateKgPerSec or 0) / 1000
	end)
	end
	if not ok then
		fwarn("[RocketIncremental] endFlight 结算异常（已强制执行飞行收尾）: " .. tostring(err))
		M.NotifyEvent:FireClient(player, { type = "log", msg = "服务端结算异常，已强制收尾: " .. tostring(err) })
	end
	-- 2026-11-29：先停推进（火箭保持未锚定，交给重力自由坠落 endFallSeconds 秒），结算立即广播；
	-- 收尾（拆焊/归位）与传送延后，让玩家看到“正常坠落”后再被传送。
	profile.flying = nil
	-- 2026-11-29：坠落用**曲线最后时刻的减速度**（不是重力）：
	-- _lastDecelAccelMs（m/s²）× scale / 1000 → studs/s²，与结束判定里的 aStud 同口径
	local fallAccel = 10
	-- 2026-11-30：直接按你的四段速度曲线求最后一刻减速度（解析值，不依赖帧采样）：
	-- 减速慢飘段 a(v) = (d/tauL)·GATE^(1/d)·v^(1-1/d)，v→0 时发散，取收尾参考速度 vMax×3%。
	do
		local f0 = runF
		if f0 then
			local mc = f0.mc or { d = 0.8, c = 1.1 }
			local dExp, cCoef = mc.d or 0.8, mc.c or 1.1
			local vMax0 = f0.vMax or 0
			local vRef = math.max(vMax0 * 0.03, 0.01)
			local aKm = 0
			if f0.quad and f0.quadP then
				local P = f0.quadP
				aKm = (dExp / math.max(P.tauL or 1e-6, 1e-6)) * (P.GATE ^ (1 / dExp)) * (vRef ^ (1 - 1 / dExp))
			else
				local T0 = f0.fuelTotalMax or f0.fuelTime or 1
				aKm = (dExp / (T0 * cCoef)) * ((f0.vFuelEnd or 0) ^ (1 / dExp)) * (vRef ^ (1 - 1 / dExp))
			end
			fallAccel = math.max(aKm * (Config.scaleStudsPerKm or 50), 10)
		end
	end
	-- 2026-11-30（用户拍板）：坠落已在飞行阶段沿曲线走完（负速度下落），结算后立即收尾/传送，不再单独坠落驱动
	local fallSeconds = 0
	-- （坠落驱动已移除：负速度段在飞行循环里沿曲线完成，结算即传送）
	-- v3 修复：settle 广播移到 pcall 外强制发送，结算计算异常客户端也能恢复 UI/相机/货币显示，不再卡在飞行态
	M.NotifyEvent:FireClient(player, {
		type = "settle",
		fallSeconds = fallSeconds,
		fallAccelStuds = fallAccel,   -- 2026-11-30：客户端用同一加速度本地驱动坠落，保持与飞行期间连续
		height = finalHeight,
		coin = coin,
		exp = exp,
		money = profile.money,
		level = profile.level,
		levelExp = profile.exp,
		levelNeed = Config.levelExp[math.min(profile.level + 1, Config.maxLevel)],
		bestHeight = profile.bestHeight,
		leveled = leveled,
	})
	-- 2026-11-29：不再向客户端推送任何结算文本（用户要求飞行结束不出现结算字）
	-- 埋点：每局关键指标 + 是否符合设计（按当前阶段目标高与期望撞击粗判）
	if runF and not runF.testMode then
		local stageIdx, st = stageForHeight(finalHeight)
		local expectedHits = ({ 2, 4, 7, 12, 14 })[stageIdx] or 0
		local target = (st and st.height) or 0
		local hits = runF.runHits or 0
		local tanks = runF.runTanks or 0
		local secs = os.clock() - (runF.runStart or os.clock())
		local model = (runF.modelId == 2) and "SLS" or "STS"
		local okH = target <= 0 or math.abs(finalHeight - target) <= math.max(1, target * 0.12)
		local okHit = math.abs(hits - expectedHits) <= math.max(2, expectedHits * 0.5)
		local scale = Config.scaleStudsPerKm or 50
		local byStage = runF.runHitsByStage or {}
		local stageStr = string.format("%d/%d/%d/%d/%d", byStage[1] or 0, byStage[2] or 0, byStage[3] or 0, byStage[4] or 0, byStage[5] or 0)
		local speedMax = math.floor((runF.runSpeedMax or 0) * scale + 0.5)
		local speedAvg = (runF.runSpeedN or 0) > 0 and math.floor((runF.runSpeedSum or 0) / runF.runSpeedN * scale + 0.5) or 0
		local line = string.format("[RUN] %s coeff=%.2f h=%.2f/%.0f hits=%d/%d (stage %s soft=%d hard=%d) tanks=%d vMax=%d vAvg=%d time=%.1f %s",
			model, runF.runLaunchCoeff or 1, finalHeight, target, hits, expectedHits, stageStr,
			runF.runSoftHits or 0, runF.runHardHits or 0, tanks, speedMax, speedAvg, secs, (okH and okHit) and "PASS" or "REVIEW")
		dfprint(line)
		local entry = {
			runId = tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999)),
			at = os.time(),
			model = model, coeff = runF.runLaunchCoeff, height = finalHeight, target = target,
			hits = hits, expectedHits = expectedHits, tanks = tanks, time = secs, pass = (okH and okHit),
			rocketId = profile.rocketId, fuelId = profile.fuelId, level = profile.level, rebirths = profile.rebirths,
			stageHits = runF.runHitsByStage, hardHits = runF.runHardHits or 0, softHits = runF.runSoftHits or 0,
			tanksByStage = runF.runTanksByStage,
			peakHeight = runF.runPeakKm, speedMax = speedMax, speedAvg = speedAvg,
			vMaxKm = runF.vMax, fuelTime = runF.fuelTime, stageReached = stageIdx,
			placeVersion = game.PlaceVersion,
		}
		_G.__RunLog = _G.__RunLog or {}
		table.insert(_G.__RunLog, entry)
		Analytics.logFlightSettled(player, {
			height = finalHeight,
			stageReached = stageIdx,
			tanks = runF.runTanks or 0,
			hits = runF.runHits or 0,
			model = model,
		})
		if (profile.totalFlights or 0) == 1 then
			Analytics.logOnboardingStep(player, 4, "First Settlement")
		end
		-- 持久埋点：独立 DataStore，按玩家 key 追加，每局 runId 唯一；清档/重进不影响
		-- 2026-12-01：埋点写库改成异步——DataStore 排队/502 时不能阻塞后面的收尾与传送，
		-- 否则客户端已经回大厅，但服务端还卡在写埋点，角色一直隐藏、WalkSpeed=0。
		task.spawn(function()
			pcall(function()
				local store = game:GetService("DataStoreService"):GetDataStore("RocketRunLog_v1")
				store:UpdateAsync("u" .. tostring(player.UserId), function(old)
					local list = (type(old) == "table") and old or {}
					list[#list + 1] = entry
					while #list > 300 do table.remove(list, 1) end
					return list
				end)
			end)
		end)
	end
	-- 升级后刷新大厅展示（等级；新解锁型号由购买事件刷新）
	-- v6.18：refreshHallRockets 加 pcall——此处抛错曾导致 cleanupFlight/teleportPlayerToDefault
	-- 全部不执行，表现为"火箭悬停高空消失 + 玩家从高空坠落"（收尾链路被首个异常截断）
	-- 坠落结束后再收尾 + 传送（期间客户端相机仍跟随火箭坠落）
	task.delay(fallSeconds, function()
	pcall(function() cleanupFlight(player, profile, rocket, true) end)
	if rocket then
		pcall(function() M.RocketVisualEvent:FireAllClients({ kind = "end", rocket = rocket }) end)
	end
	pcall(function()
		if M.refreshHallRockets then M.refreshHallRockets(player) end
	end)
	-- v7.7：结算后刷新 LaunchSite 信息牌累计数据（由 Server_Scene 注册）
	pcall(function()
		if M.refreshPlayerInfo then M.refreshPlayerInfo() end
	end)
	-- v3：结算后玩家就近重生（起飞点旁边），不再每次传回默认出生点；取消登机与飞行中主动脱离不传送
	-- v6.16：先收尾拆 Weld（cleanupFlight 内含 disengageRocketPhysics）再传送玩家——
	-- 旧顺序先传送时 Weld 未拆：设置 hrp.CFrame 会被 WeldConstraint 拖回火箭，且未锚定的火箭被拉向重生点，
	-- 表现为"玩家先弹回、火箭先到重生点再瞬移发射台"；拆净 Weld 后玩家传送不再联动火箭
	-- v6.18：cleanupFlight 与 teleportPlayerToDefault 各自独立 pcall——收尾任何一步抛错
	-- （火箭销毁/角色销毁/表异常）都不再阻断另一侧，保证"火箭归位"与"玩家传送"独立必达
	-- cleanupFlight / RocketVisualEvent end 已提前到 settle 之前
	pcall(function()
			if Config.endFlightWorldTarget and M.teleportPlayerToWorld then
				M.teleportPlayerToWorld(player, Config.endFlightWorldTarget)
			else
				M.teleportPlayerToDefault(player, rocket)
			end
		end)  -- v3：默认就近重生（起飞点旁边）
	-- 2026-11-30：玩家传送/镜头切回角色后再把火箭归位——避免镜头还跟着坠落火箭时，
	-- 火箭先瞬移回发射台导致镜头猛跳。
	task.delay(0.3, function()
		pcall(function()
			if rocket and rocket.Parent then
				if stateOf(rocket) then
					callScene("resetRocketToHome", rocket)
				elseif not callScene("resetRocketToHome", rocket) then
					callScene("setRocketPromptEnabled", rocket, true)
				end
			end
		end)
	end)
	-- 2026-11-30：障碍地形改客户端每局本地生成（每人一套），服务端不再重生成/刷新
	-- v6.18 双保险：若角色在飞行结束瞬间正处于销毁（hrp 不可用、传送被跳过），
	-- 新角色生成时由 ensureLaunchSiteSpawn 的 CharacterAdded 绑定自动传送到 Pad 重生点；
	-- 此处再挂一次性兜底，确保即使该绑定异常也有第二通道（幂等：传送后即断连）
	local tc = player.Character
	if tc then
		local thrp = tc:FindFirstChild("HumanoidRootPart")
		if not thrp then
			local onceConn = nil
			onceConn = player.CharacterAdded:Connect(function(newChar)
				onceConn:Disconnect()
				pcall(function()
					local newHrp = newChar:FindFirstChild("HumanoidRootPart")
					if newHrp and M.launchSiteEnabled() then
						local prof = M.getProfile(player)
						local i = prof and prof.launchPad
						local r = i and M.respawnPos(i)
						if r then
							newHrp.CFrame = CFrame.new(r + Vector3.new(0, 2, 0))
							newHrp.AssemblyLinearVelocity = Vector3.new()
							fwarn("[RocketIncremental] 飞行结束兜底传送新角色: " .. tostring(player.Name) .. " -> " .. tostring(r))
						end
					end
				end)
			end)
		end
	end
	-- v57（关键健壮性）：结算抛错也**必须**收尾。旧实现把 cleanupFlight 写在结算 pcall 内，
	-- 结算一抛错就直接跳过归位 → 火箭悬停高空 / 玩家回不来 / 只能等死亡兜底。
	if not ok then
		fwarn("[RocketIncremental] 结算异常（已跳过，收尾仍执行）: " .. tostring(err))
		pcall(function() M.NotifyEvent:FireClient(player, { type = "log", msg = "结算异常: " .. tostring(err) }) end)
	end
	if profile.flying ~= nil then   -- 结算抛错导致 flying 未被清 → 补做收尾（幂等）
		pcall(function() cleanupFlight(player, profile, rocket) end)
		if rocket then
			pcall(function() M.RocketVisualEvent:FireAllClients({ kind = "end", rocket = rocket }) end)
		end
		pcall(function()
			if Config.endFlightWorldTarget and M.teleportPlayerToWorld then
				M.teleportPlayerToWorld(player, Config.endFlightWorldTarget)
			else
				M.teleportPlayerToDefault(player, rocket)
			end
		end)
	end
	end)   -- task.delay(fallSeconds)
end
-- ==================== 2026-11-13 测试模式：原始地形模板 + 指定密度 ====================
-- 不做自定义模型：复用 Config.terrainGen 的原始 bands/模板，按密度重算每带数量；
-- 跳过隔断线/陷阱和燃料罐，只保留普通障碍。
local function buildTestTerrain()
	local T = Config.testRun
	local maxKm = T.heightKm or 100
	local src = Config.terrainGen
	local minGap = T.minGapStuds or 0

	local function pickTemplate(km)
		local candidates, total = {}, 0
		for _, b in ipairs(src.bands or {}) do
			if (b.yMax - b.yMin) > 0.5
				and not string.find(b.template or "", "Fueltank", 1, true)
				and (b.rMin or 50) < 150
				and km >= b.yMin and km < b.yMax then
				candidates[#candidates + 1] = b
				total = total + (b.weight or 0)
			end
		end
		if #candidates == 0 then
			local best, bestDist
			for _, b in ipairs(src.bands or {}) do
				if (b.yMax - b.yMin) > 0.5 and not string.find(b.template or "", "Fueltank", 1, true) and (b.rMin or 50) < 150 then
					local mid = (b.yMin + b.yMax) * 0.5
					local d = math.abs(mid - km)
					if not bestDist or d < bestDist then best, bestDist = b, d end
				end
			end
			return best
		end
		local roll = math.random() * total
		local acc = 0
		for _, b in ipairs(candidates) do
			acc = acc + (b.weight or 0)
			if roll <= acc then return b end
		end
		return candidates[#candidates]
	end

	local bands = {}
	-- 障碍：2km 起（原表 0–2 无障碍），高度均分 N 个槽，每槽一个；槽内 y/角度/半径随机
	local obsStart, obsEnd = 2, maxKm
	local obsHeight = math.max(0, obsEnd - obsStart)
	local obsCount = math.floor((T.densityPerKm or 2) * obsHeight + 0.5)
	if obsCount > 0 and obsHeight > 0 then
		local slot = obsHeight / obsCount
		for i = 1, obsCount do
			local y0 = obsStart + (i - 1) * slot
			local y1 = y0 + slot
			local ref = pickTemplate((y0 + y1) * 0.5)
			if ref then
				bands[#bands + 1] = {
					yMin = y0, yMax = y1,
					template = ref.template,
					weight = 1,
					kMin = (T.uniformScale and 1.0 or ref.kMin), kMax = (T.uniformScale and 1.0 or ref.kMax),
					gap = minGap,
					rMin = ref.rMin or 50, rMax = ref.rMax or 52, hb = ref.hb or -3,
				}
			end
		end
	end
	-- 燃料罐：20–100km（原表有罐的高度），高度均分槽，每槽一个
	local tankStart, tankEnd = 20, maxKm
	local tankHeight = math.max(0, tankEnd - tankStart)
	local tankCount = math.floor((T.tankDensityPerKm or 0) * tankHeight + 0.5)
	if tankCount > 0 and tankHeight > 0 then
		local slot = tankHeight / tankCount
		for i = 1, tankCount do
			local y0 = tankStart + (i - 1) * slot
			local y1 = y0 + slot
			bands[#bands + 1] = {
				yMin = y0, yMax = y1,
				template = "Obstacles.Fueltank",
				weight = 1,
				kMin = 1, kMax = 1,
				gap = minGap,
				rMin = 50, rMax = 52, hb = 1,
			}
		end
	end
	return { tryTimes = 120, fillRate = 0.45, useCount = true, bands = bands }, maxKm
end

local function prepareTestTerrain()
	local T = Config.testRun
	local seed = T.seed or 0
	if seed == 0 then seed = math.random(1, 999999) end
	math.randomseed(seed)
	local cfg, maxKm = buildTestTerrain()
	TerrainGen.generate(cfg, workspace, Config.scaleStudsPerKm or 50)
	local folder = workspace:FindFirstChild("GeneratedObstacles")
	local obs, tanks = 0, 0
	local bins, tankBins = {}, {}
	local SCALE = Config.scaleStudsPerKm or 50
	local pad = T.tankHitboxPad or 0
	if folder then
		for _, ob in ipairs(folder:GetChildren()) do
			local isTank = string.find(ob.Name, "Fueltank", 1, true) ~= nil
			if isTank then
				tanks = tanks + 1
				if pad > 0 then
					local add = Vector3.new(pad * 2, pad * 2, pad * 2)
					for _, d in ipairs(ob:GetDescendants()) do
						if d:IsA("BasePart") and d.Name:sub(1, 6) == "Hitbox" then d.Size = d.Size + add end
					end
				end
			else
				obs = obs + 1
			end
			local pos = ob:IsA("BasePart") and ob.Position or ob:GetPivot().Position
			local idx = math.floor((pos.Y / SCALE) / 10) + 1
			if isTank then tankBins[idx] = (tankBins[idx] or 0) + 1 else bins[idx] = (bins[idx] or 0) + 1 end
		end
	end
	local dist, tdist = {}, {}
	for i = 1, math.ceil(maxKm / 10) do
		dist[#dist + 1] = string.format("%d-%d:%d", (i - 1) * 10, i * 10, bins[i] or 0)
		tdist[#tdist + 1] = string.format("%d-%d:%d", (i - 1) * 10, i * 10, tankBins[i] or 0)
	end
	fprint("[T-DIST] obstacles " .. table.concat(dist, " "))
	fprint("[T-DIST] tanks     " .. table.concat(tdist, " "))
	return obs, tanks, maxKm, seed
end


local function startFlight(player, launchCoeff)
	local profile = M.getProfile(player)
	if profile.flying then
		-- v3 修复：重复起飞请求带日志拒绝（玩家控制台可见，避免静默忽略后客户端卡在 flying）
		dfprint("[RocketIncremental] 上一次飞行未结束，已拒绝新发射：" .. tostring(player.Name))
		-- 重复请求静默拒绝（客户端通常已处于飞行态，不再刷屏）
		return
	end
	-- v3 复查：未登机（无 boardedRocket）时拒绝发射，防止伪造 LaunchEvent 触发空飞结算
	if not profile.boardedRocket then
		fwarn("[RocketIncremental] 未登机发射被拒：" .. tostring(player.Name))
		M.NotifyEvent:FireClient(player, { type = "log", msg = "Not boarded; launch rejected." })
		return
	end
	-- v29 防御：登机对象必须是一枚火箭 Model。
	-- Workspace 继承自 Model，回溯出错时 boardedRocket 会变成 Workspace 本身 →
	-- 飞行把整张地图当火箭驱动（16000+ 零件被 engage、pv 变成 workspace.CameraAnchor）。
	do
		local br = profile.boardedRocket
		if not br:IsA("Model") or br:IsA("Workspace") or br == workspace then
			fwarn("[RocketFlight] 登机对象非法，拒绝发射并重置：" .. tostring(br:GetFullName()))
			M.NotifyEvent:FireClient(player, { type = "log", msg = "Boarding target invalid; please board again." })
			profile.boardedRocket = nil
			return
		end
	end
	local _test = Config.testRun and Config.testRun.enabled
	if _test and M.__testPreparing then
		M.NotifyEvent:FireClient(player, { type = "log", msg = "Test terrain generating; launch ignored." })
		return
	end
	if _test then M.__testPreparing = true end
	local flightsBefore = profile.totalFlights or 0
	if flightsBefore == 0 then
		Analytics.logOnboardingStep(player, 3, "First Launch")
	elseif flightsBefore == 1 then
		Analytics.logOnboardingStep(player, 5, "Second Launch")
	end
	local _testObsTotal, _testTankTotal, _testMaxKm, _testSeed = 0, 0, 0, 0
	if _test then
		_testObsTotal, _testTankTotal, _testMaxKm, _testSeed = prepareTestTerrain()
		if M.primeObstacleCache then M.primeObstacleCache() end
		fprint(string.format("[T] PREP speed=%d density=%.2f tankDensity=%.2f height=%.0fkm obs=%d tanks=%d seed=%d",
			Config.testRun.speedStuds or 100, Config.testRun.densityPerKm or 2, Config.testRun.tankDensityPerKm or 0,
			Config.testRun.heightKm or 100, _testObsTotal, _testTankTotal, _testSeed))
	end
	local thrust, fuelTime, vMax, height = launchStats(profile, launchCoeff)
	-- 2026-11-29：实际积分按**模型曲线**（Config.modelCurves）走，与 launchStats 的解析高度同源
	local mc = (Config.modelCurves and Config.modelCurves[modelOfRocket(profile.rocketId)]) or Config.modelCurves[1]
	local curA = mc.a or 2.5
	local curD = mc.d or 0.8
	local curC = mc.c or 1.1
	-- 加速段占总高度权重（由指数/减速时间系数解析积分得出）
	local accelWeight = (1 / (curA + 1))
		/ (1 / (curA + 1) + curC / (curD + 1))
	-- B方案：对称分段减速四段派生参数（vMax>GATE 时 f.quad=true；否则走旧两段）
	local quad = vMax * (Config.scaleStudsPerKm or 50) > Config.gateSpeed   -- 分界以 studs/s 计（200studs/s=4km/s）
	local quadP = nil
	if quad then
		local pa = mc.pa or 0.4
		local pd = mc.pd or 0.25
		local c = curC
		local a = curA
		local d = curD
		local GATE = Config.gateSpeed / (Config.scaleStudsPerKm or 50)   -- studs/s→km/s
		local kv = vMax - GATE
		-- v4.1：与 launchStats 同源的 sv 平滑（余量 0~2 km/s 内高速段从 0 长出）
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
		quadP = {
			T = fuelTime, t0 = t0, tauHa = tauHa, Tdec = Tdec,
			tauHd = tauHd, tauL = tauL, GATE = GATE, kv = kv,
			a = a, d = d, vMax = vMax,
			HaccLow = HaccLow,
			HT = HaccLow + tauHa * (GATE + kv / 2),
			HdecHigh = tauHd * (vMax - kv / 2),
			Hmax = height,
		}
	end
	local rot = CFrame.new()
	local curRocket = profile.boardedRocket
	if curRocket then
		local pr = curRocket:GetPivot()
		rot = pr - pr.Position
	end
	-- vN：流式加载复制焦点跟随火箭——登机发射后把焦点绑到火箭主部件（v28 物理驱动
	-- 火箭真身沿轨迹移动），8000studs 高空火箭及沿途内容不再被 Streaming 卸载；收尾恢复
	pcall(function()
		local focusPart = curRocket and (curRocket.PrimaryPart or curRocket:FindFirstChildWhichIsA("BasePart"))
		if focusPart then player.ReplicationFocus = focusPart end
	end)
	profile.flying = {
		t = 0,
		phase = "accel",
		fuelBurned = 0,     -- 2026-12-01：累计真正烧掉的燃料时间（只算燃烧，不算滑行）
		tankFuelAdded = 0,  -- 2026-12-01：罐子额外补的总燃料时间（不计入分离总预算的初始 T）
		v = 0,
		height = 0,
		vFuelEnd = 0,
		_switchT = 0,           -- v6.45：加速→减速切换时刻（HUD 衔接桥接锚点）
		zeroSpeedTimer = 0,      -- v3：速度≤0 持续计时（v7.0 起结束判定改下落速度超临界，本字段兼容遗留引用）
		engineStopped = false,  -- v3：StopEngine 停止推进标志（v7.0 起 StopEngine 为滑行档按钮，本字段保留兼容）
		fallT = 0,              -- v7.0：下落计时（s）——减速慢飘结束且物理停落后开始累计
		fallVel = 0,            -- v7.0：下落速度（stud/s）= 减速慢飘期加速度×下落时间，超临界结束飞行
		thrust = thrust,
		fuelTime = fuelTime,
		fuelTotalMax = fuelTime,   -- v41：本局燃料上限（吃燃料罐只能补到这里，进度条不会超满）
		vMax = vMax,
		heightTotal = height,
		accelWeight = accelWeight,
		quad = quad,          -- B方案：四段模式（vMax>GATE）
		quadP = quadP,        -- B方案：四段派生参数（quad=false 时 nil）
		mc = mc,              -- 2026-11-29：本局模型曲线（加速/减速指数）
		lastHit = 0,
		testMode = _test,
		testHits = 0,
		testPassed = 0,
		testObstacleTotal = _testObsTotal,
		testTankTotal = _testTankTotal,
		testTankCollected = 0,
		testTankMissed = 0,
		testTime = 0,
		testHeightEnd = _testMaxKm,
		testSeed = _testSeed,
		testSpeed = Config.testRun and Config.testRun.speedStuds or 100,
		testDensity = Config.testRun and Config.testRun.densityPerKm or 2,
		testTankDensity = Config.testRun and Config.testRun.tankDensityPerKm or 0,
		hitSlowUntil = 0,       -- v5.2：障碍减速窗口截止时间（f.t 小于该值时每帧在公式值上再扣 hitSlowReduction）
		hitSlowReduction = 0,   -- v5.2：当前减速窗口每帧扣除量
		creditedMoney = 0,  -- v9：飞行应得金币累计（推进帧只累计不入账，结算一次性入账）
		obstacleMoney = 0,  -- v6.31：撞击障碍累计奖励（推进帧只累计不入账，结算并入一次性入账）
		creditedExp = 0,    -- v3.5：实时到账已入账经验（同上；中途退出保留已入账部分）
		rocket = curRocket, -- 本次登机的火箭实例（多玩家各乘各的）
		stageIdx = 1,           -- v38：当前活跃模块索引（1..N-1 可分离，最后一段永不分离）
		modelId = modelOfRocket(profile.rocketId),   -- 2026-11-12：当前飞行模型（曲线/血条用）
		stages = collectStages(curRocket),   -- v38：动态段列表（按 StageN 编号排序，适配任意段数）
		stageHits = 0,          -- vSep：当前模块已承受撞击次数
		runHits = 0,           -- 埋点：本局撞击次数
		runTanks = 0,          -- 埋点：本局吃到燃料罐次数
		runHitsByStage = { 0, 0, 0, 0, 0 },  -- 埋点：各阶段撞击次数（阶段1..5）
		runSoftHits = 0,       -- 埋点：软碰撞（云）次数
		runHardHits = 0,       -- 埋点：硬障碍次数
		runTanksByStage = { 0, 0, 0, 0, 0 }, -- 埋点：各阶段吃罐次数
		runStart = os.clock(), -- 埋点：本局开始时间
		runLaunchCoeff = launchCoeff, -- 埋点：发射蓄力倍率
		-- vSep：分离段下落由模块级 fallingStages 独立心跳驱动（不随飞行结束停摆）
		rot = rot,          -- 起飞朝向：保留模板原始旋转（v9 回滚摆位驱动后仅历史兼容，推进帧不再引用）
		-- v3.4：不再使用 lastRocketPos——速度差分起点改取物理实际位置 pv.Position（闭环纠偏：
		--       目标圆位置与物理实际位置的偏差直接进入速度修正项，杜绝绕行时半径随位置误差/插值
		--       漂移而"越绕越近"；首帧 prev=起飞点，速度≈0 平滑起步）
		basePos = curRocket and curRocket:GetPivot().Position or Vector3.new(0, 2, 0), -- v3修复：火箭实际停放位置（发射台），飞行从该位置垂直上升
		-- v3.1：圆柱侧面左右控制（服务端权威）——圆心=世界原点，半径=起飞点水平距原点距离，
		--       θ 初始=起飞点方位角（θ=0 即起飞点，无跳变）；ctrl 为按键净方向（-1 左/0/1 右）
		angle  = 0,         -- 当前圆周角 θ（弧度），推进循环内累加
		radius = 1,         -- 圆柱半径（起飞点水平距原点距离，保底 1 防除零；起飞瞬间固定，全程不重算）
		radiusCur = 1,      -- v33：当前实际半径（studs，动态；初始=起飞半径，超速扩圈/回落收圈）
		radiusBase = 1,     -- v33：起飞固定半径（studs，收圈目标；= radius 初始值，此后 radius 仅作基准）
		radiusFrom = 1,     -- v33：当前过渡起点半径（studs）
		radiusTo = nil,     -- v33：当前过渡目标半径（studs；nil=无过渡）
		radiusT = 0,        -- v33：过渡已用时间（秒）
		ctrl   = 0,         -- 当前净方向：-1（左）/ 0 / 1（右）
		ctrlL  = false,     -- 左键按住标志（防重复按下步进）
		ctrlR  = false,     -- 右键按住标志（防重复按下步进）
		tapDeg = 0,         -- v6.11：单击步进剩余角度（度），推进循环内以 TAP_SPEED_DEG 平滑转完（替代瞬时跳 f.angle）
		-- v3.4.1 回滚：bank / bankVel 字段已删除（服务端倾斜实现移除，见推进循环注释）
		inputLockH = 6,     -- v3.4：起飞保护期高度（studs，下方按火箭包围盒/Config 计算覆盖）
		clientDrive = (Config.clientDrive == true), -- 客户端权威横移
	}
	local bp = profile.flying.basePos
	profile.flying.angle = math.atan2(bp.Z, bp.X)
	profile.flying.radius = math.max(math.sqrt(bp.X * bp.X + bp.Z * bp.Z), 1)
	-- v33：动态半径初始化——radiusCur/radiusBase 继承起飞半径（此后 radius 仅作基准不被改写）
	profile.flying.radiusCur = profile.flying.radius
	profile.flying.radiusBase = profile.flying.radius
	profile.flying.radiusFrom = profile.flying.radius
	-- v3.4 问题2：起飞保护期高度——优先取火箭模型包围盒高度（约一个身位），并保底 Config.inputLockThreshold
	local lockH = Config.inputLockThreshold or 6
	if Config.inputLockAutoHeight ~= false and curRocket then
		local _, sB = worldAABB(curRocket, "CameraAnchor")   -- v60：用世界 AABB 高度（OBB 会差好几倍）
		if sB and sB.Y and sB.Y > 0 then
			lockH = math.max(lockH, sB.Y)
		end
	end
	profile.flying.inputLockH = lockH
	-- 状态机：登机完成 → 发射中
	if profile.boardedRocket then   -- vFueltank4：setRocketState 内部对无状态火箭自行 return，无需外层再判 stateOf
		callScene("setRocketState", profile.boardedRocket, "Launching")
	end
	-- v7.8：起飞成功 → 信息牌状态刷新为 Flying
	pcall(function() if M.refreshPlayerInfo then M.refreshPlayerInfo() end end)
	-- v3：广播带世界最高纪录初值，客户端 MaxHeightLabel 显示"世界最高"；燃料倒计时带总燃料时间
	M.NotifyEvent:FireClient(player, { type = "flying_start", vMax = vMax, heightMax = height, mult = (Config.levelMult[profile.level] or 1), worldBest = worldBestHeight, bestHeight = profile.bestHeight, fuelTotal = fuelTime, inputLock = (Config.inputLockThreshold or 6), scaleStudsPerKm = (Config.scaleStudsPerKm or 100), gateSpeed = (Config.gateSpeed or 200), stageHeights = STAGE_HEIGHTS, cameraShake = Config.cameraShake })   -- v55：镜头震动参数随起飞广播下发（CameraShake 据此覆盖兜底 CFG）
	-- v21：向所有客户端广播本地摆位 start——携带起飞基点/半径/初始角/朝向/缩放系数，
	-- 客户端据此初始化对真实火箭的本地平滑摆位（服务端不再移动真实火箭）
	local fv = profile.flying
	-- v37（用户拍板）：**不摆正朝向**。起飞姿态 = 火箭在发射台上的摆放姿态（homeCF）。
	-- 旧版强制 PivotTo(lookAt 圆心) 会让火箭在起飞瞬间转身，和台上摆好的角度对不上，
	-- 还会把相机甩一圈。现在只记当前偏航作自转基准，之后自转严格跟随公转。
	if curRocket then
		if not fv.physEngaged then
			engageRocketPhysics(curRocket, player.Character)
			fv.physEngaged = true
		end
		-- 客户端权威横移：必须先 engage（解锁全部件）再交网络所有权，否则 Anchored 会拒绝
		if fv.clientDrive then
			local pv0 = curRocket.PrimaryPart or curRocket:FindFirstChildWhichIsA("BasePart", true)
			if pv0 then
				local ok, err = pcall(function() pv0:SetNetworkOwner(player) end)
				if not ok then fwarn("[Flight] 客户端权威：SetNetworkOwner 失败: " .. tostring(err)) end
			end
			fv._clientOwnerPart = pv0
		end
		if not fv.spinInit then
			fv.spinInit = true
			local ppInit = curRocket.PrimaryPart or curRocket:FindFirstChildWhichIsA("BasePart", true)
			if ppInit then
				pcall(function()
					ppInit.AssemblyLinearVelocity = Vector3.new()
					ppInit.AssemblyAngularVelocity = Vector3.new()
				end)
					-- v61：优先读放置时记下的真实朝向。CameraAnchor 的旋转恒为单位，
					-- 直接读 ppInit.CFrame 会得到 yaw=0，导致飞行中模型固定歪一个角（“飞起来就斜着”）。
					local yaw0 = curRocket:GetAttribute("PlaceYaw")
					if yaw0 == nil then
						local _, _y, _ = ppInit.CFrame.Rotation:ToEulerAnglesYXZ()
						yaw0 = _y
					end
					fv.spinYaw0 = yaw0
					fv.angle0 = fv.angle
				end
			end
		end
	if curRocket then
		M.RocketVisualEvent:FireAllClients({
			kind = "start",
			rocket = curRocket,
			basePos = fv.basePos,
			clientDrive = fv.clientDrive,
			radius = fv.radius,
			angle0 = fv.angle,
			rot = rot,
			scale = (Config.scaleStudsPerKm or 100),
			-- v27：本地公式模拟参数——客户端拿到后按解析公式本地连续计算轨迹（不依赖逐帧广播
			-- 阶梯值摆位），服务端广播降级为低频对时快照；障碍窗口经 RocketSlowActive 切换跟随
			-- 2026-11-30：障碍改客户端本地生成，随 start 下发地形配置
			terrainGen = Config.terrainGen,
			terrainScale = (Config.scaleStudsPerKm or 50),
			fuelTime = fv.fuelTime,
			heightTotal = fv.heightTotal,
			accelWeight = fv.accelWeight,
			accelExponent = curA,
			decelExponent = curD,
			decelTimeCoeff = curC,
			gateSpeed = Config.gateSpeed / (Config.scaleStudsPerKm or 50),   -- 广播 km/s 域值（客户端复刻同源公式）
			accelHighRatio = mc.pa or 0.4,
			decelHighRatio = mc.pd or 0.25,
			holdSpeedDeg = Config.holdSpeedDeg,
			tapStepDeg = Config.tapStepDeg,
			tapSpeedDeg = 120,   -- 与推进循环 TAP_SPEED_DEG 常量一致（客户端复刻单击斜坡）
			vMax = fv.vMax,      -- v6.30：理论最大速度（thrust×fuelTime），供客户端按 f.v/f.vMax 复刻速度绑定角速度
			inputLockH = fv.inputLockH,
		})
	end
	M.NotifyEvent:FireClient(player, { type = "log", msg = string.format("飞行开始 coeff=%.2f 火箭=%s 理论高=%s", launchCoeff, curRocket and curRocket.Name or "?", fmtHeight(height)) })
	if _test then M.__testPreparing = false end
end
-- ==================== 每帧推进所有飞行中的玩家 ====================
local TAP_SPEED_DEG = 120
-- accelFromV 定义在本文件末尾；此处必须先做局部前置声明，否则下面 Heartbeat 闭包里
-- 的引用会被编译成全局查找（nil），每帧报 "attempt to call a nil value" 整帧跳过
-- → 火箭既不加速度也没速度 → 解锁后直接自由落体穿模。
local accelFromV
RunService.Heartbeat:Connect(function(dt)
	for player, profile in pairs(M.profiles) do
		local f = profile.flying
		if f then
			-- 单玩家推进体整体容错：任一帧 PivotTo/广播异常只告警并跳过该帧，
			-- 不中断 HUD 推送与后续推进，保证高度继续走到 endFlight（角色恢复+归位必然执行）
			local ok, err = pcall(function()
				-- v15：首帧做一次公式摆位初始化（全部件锚定 + 关碰撞），后续帧直接 PivotTo 摆位
				if not f.physEngaged then
					engageRocketPhysics(f.rocket, player.Character)
					f.physEngaged = true
				end
				-- v37：**不摆正朝向**（起飞姿态 = 台上摆放姿态），只记自转基准。
				if not f.spinInit then
					f.spinInit = true
					local ppInit = f.rocket and (f.rocket.PrimaryPart or f.rocket:FindFirstChildWhichIsA("BasePart", true))
					if ppInit then
						-- v61：同 start 分支——读放置时记下的真实朝向（anchor 旋转恒为单位，读不出模型朝向）
						local yaw0 = f.rocket:GetAttribute("PlaceYaw")
						if yaw0 == nil then
							local _, _y, _ = ppInit.CFrame.Rotation:ToEulerAnglesYXZ()
							yaw0 = _y
						end
						f.spinYaw0 = yaw0
						f.angle0 = f.angle
					end
				end
				f.t += dt
				-- 2026-12-01：累计真正燃烧的燃料时间（截止时间内的部分），供分离总预算使用；滑行时间不计
				if not f.testMode then
					local tPrev = f.t - dt
					local burnDt = math.max(0, math.min(f.t, f.fuelTime or 0) - tPrev)
					if burnDt > 0 then f.fuelBurned = (f.fuelBurned or 0) + burnDt end
				end
				-- v10.0：逐帧积分（用户拍板：废闭式公式，a=a(v) 积分）——
				-- 每帧按当前速度反推理论加速度 a(v)，v+=a·dt、h+=v·dt；撞击突变扣速直接改 f.v，
				-- 下一帧按新 v 查加速度（惩罚自然成立，无回升窗口）。
				-- zeroForced 冻结：速度保持 0、高度不再上升，由下方零速持续计时结算。
				if f.testMode then
					-- 测试：恒定速度，不耗燃料/不加速减速；真实火箭仍由服务端物理驱动
					f.v = (f.testSpeed or 100) / (Config.scaleStudsPerKm or 50)
					f.height = math.max(0, f.height + f.v * dt)
					f.testTime = (f.testTime or 0) + dt
					f._accelKm = 0
					f.phase = "accel"
				elseif f.zeroForced and f.phase ~= "decel" then
					f.v = 0
				elseif f.phase == "accel" then
					local aKm = accelFromV(f, f.v)
					-- 起步保底：幂函数曲线起点平缓（t→0 时 a→0），离散积分首帧 v=0→a=0 会死区；
					-- 第一帧理论速度 vFirst 对应平均加速度 vFirst/dt，v<vFirst 时用该保底起步，贴合原曲线
					local vFirst = 0
					local baseT = f.fuelTotalMax or f.fuelTime
					if f.quad and f.quadP then
						local P = f.quadP
						vFirst = P.GATE * (dt / math.max(P.t0, 1e-6)) ^ P.a
					else
						vFirst = f.vMax * (dt / math.max(baseT, 1e-6)) ^ ((f.mc and f.mc.a) or 2.5)
					end
					if f.v < vFirst then
						aKm = math.max(aKm, vFirst / math.max(dt, 1e-4))
					end
					-- v4.1：sv 平滑后 kv 极小时高速段加速度会很大，钳到 vMax 防单帧过冲
					-- 2026-11-30：罐子补速可能超过本型号顶速（补到 400），超过部分平滑回落到 vMax，不瞬切
					if (f.v or 0) > (f.vMax or math.huge) + 1e-6 then
						f.v = math.max(f.vMax or 0, f.v - 2.5 * dt)
					else
						f.v = math.min(f.vMax or math.huge, math.max(0, f.v + aKm * dt))
					end
					f.height = math.max(0, f.height + f.v * dt)
					f._accelKm = aKm
					f._lastAccelMs = aKm * 1000   -- 2026-11-30：记录最后一刻加速度（m/s²），坠落用
					if f.quad and f.quadP then
						if f.t >= f.quadP.T then
							f.phase = "decel"
							f.vFuelEnd = f.v
							f._switchT = f.t
							dfprint(string.format("[DECEL] t=%.2f v=%.3f vMax=%.3f quad=true tauL=%.2f tauHd=%.2f", f.t, f.v or 0, f.vMax or 0, (f.quadP and f.quadP.tauL) or -1, (f.quadP and f.quadP.tauHd) or -1))
						end
					elseif f.t >= f.fuelTime then
						f.phase = "decel"
						f.vFuelEnd = f.v
						f._switchT = f.t
						dfprint(string.format("[DECEL] t=%.2f v=%.3f vMax=%.3f quad=false", f.t, f.v or 0, f.vMax or 0))
					end
				else
					local aKm = accelFromV(f, f.v)
					-- 2026-11-30（用户拍板）：减速段不再夹在 0——速度转负后继续沿曲线下坠，飞行状态保持到传送
					f.v = f.v + aKm * dt
					f.height = math.max(0, f.height + f.v * dt)
					f._accelKm = aKm
					if math.abs(aKm) > 1e-9 then f._lastAccelMs = aKm * 1000 end
				end
				-- 埋点：速度/峰值高度采样（km/s，结算时换算成 studs/s）
				if not f.testMode then
					local vNow = f.v or 0
					if vNow > (f.runSpeedMax or 0) then f.runSpeedMax = vNow end
					f.runSpeedSum = (f.runSpeedSum or 0) + vNow
					f.runSpeedN = (f.runSpeedN or 0) + 1
					if (f.height or 0) > (f.runPeakKm or 0) then f.runPeakKm = f.height end
				end
								-- v11：四段曲线分段标记（进入每段打印一次：飞行秒数 t 与当前速度 v）
				local segNow
				if f.phase == "accel" then
					segNow = (f.quad and f.quadP and f.v >= f.quadP.GATE) and "加速高速段" or "加速低速段"
				else
					segNow = (f.quad and f.quadP and f.v > f.quadP.GATE) and "减速高速段" or "减速慢飘段"
				end
				if f._seg ~= segNow then
					if f._seg then
						dfwarn("[RocketIncremental][SEG] 离开" .. f._seg .. " t=" .. string.format("%.2f", f.t) .. "s v=" .. string.format("%.3f", f.v) .. "km/s")
					end
					dfwarn("[RocketIncremental][SEG] 进入" .. segNow .. " t=" .. string.format("%.2f", f.t) .. "s v=" .. string.format("%.3f", f.v) .. "km/s")
					f._seg = segNow
				end
				-- 2026-12-01：三档速度工具（FullCharge/HalfCharge/滑行）已废弃，飞行全程按曲线积分
				-- v10.0：撞击为帧间突变（cloudHit/applyAabbHit 直接改 f.v），无回升窗口——
				-- 下一帧按新 v 查 a(v) 自然演化：加速段 a(v) 正值恢复推进，减速段 a(v) 负值继续制动，
				-- 撞到 0 时 a(0)=0 由下方零速计时结算。旧 hitSlow 回升窗口逻辑已移除。
				-- 2026-11-12（用户拍板）：取消燃料节点自动分离，只有撞击耗尽血条才掉级。
				local stageCount = (f.stages and #f.stages) or 0
				if not profile.flying then return end
				-- 火箭失效兜底：登机火箭已销毁/离开工作区 → 立即结束飞行（恢复角色 + 归位 + 恢复 Prompt）
				local rocket = f.rocket
				if not rocket or not rocket.Parent then
					M.NotifyEvent:FireClient(player, { type = "log", msg = "Rocket lost; flight ended." })
					endFlight(player, profile, f.height)
					return
				end
				-- 手动障碍检测（随机概率碰撞已移除，改为检测已放置的障碍模型）
				-- v3.6：已移除 obstacleStartPercent（60%~100% 段判定），全高度段均可命中
				local stageIdx = stageForHeight(f.height)
				local basePos = f.basePos or Vector3.new(0, 2, 0)
				-- v5.7 输入超时权威兜底：客户端按住心跳每 0.5s 刷新 lastMoveAt；若 ctrl 非 0 且
				-- 超过 2.0s 无任何新 MoveEvent（Up 事件丢失/客户端异常/窗口失焦），服务端强制清停，
				-- 杜绝"点一下/松手后火箭无限转"。心跳持续刷新时间，长按不受影响。
				if (f.ctrl or 0) ~= 0 and (os.clock() - (f.lastMoveAt or 0)) > 2.0 then
					f.ctrl = 0
					f.ctrlL = false
					f.ctrlR = false
					f.pressT = nil   -- v56：输入超时清停时一并清按住时长
				end
				-- v3.1：圆柱侧面——半径固定，θ 按按键净方向 ×dt 累加（长按角速度），高度持续递增；
				--       位置 = (r·cosθ, 起飞Y + 高度, r·sinθ)，玩家不可控上升、可控圆周角度
				-- v3.2：方向修正——左钮(A/-1)应为逆时针(视觉左移)、右钮(D/+1)应为顺时针(视觉右移)。
				--       实测方向反了：改为对 ctrl 取反，整体反转 θ 累加方向（长按角速度）
				-- v3.4 问题2：起飞保护期——已上升高度（studs，f.height 为 km 显示值需乘缩放系数）
				--       < 火箭模型高度（约一个身位）时忽略左右输入：θ 不累加（长按不生效；
				--       MoveEvent 里的 tap 步进同样被门控），上升正常
				-- v6.11：角度命令统一为"角速度命令 omegaCmd"（弧度/秒）——长按 ctrl 角速度 + 单击 tap
				--       脉冲叠加；物理驱动与 f.angle 累加共用同一命令，保证"按多快就转多快"、
				--       位置与角度严格同步（旧实现 tap 直接瞬时跳 f.angle，物理位置跟不上 → 单击无效/跳变）
				local omegaCmd = 0
				if (f.height or 0) * (Config.scaleStudsPerKm or 100) >= (f.inputLockH or Config.inputLockThreshold or 6) then
					-- v6.30：角速度与真实速度绑定——速度比 = 当前速度 / 理论最大速度（f.vMax，thrust×fuelTime），
					-- 长按/单击的最大角速度均按该比例缩放：慢速时转弯慢、全速时才达到最大角速度（真实感）。
					-- 收尾归零（zeroForced、v=0）时比例=0 → 角速度=0，悬停不再空转。
					-- v30.1（用户红线）：绕圆心角速度为 Config 恒定值（holdSpeedDeg=60°/s；tap 恒 TAP_SPEED_DEG），
					-- 删除 v6.30 速度比缩放 spdRatio，任何因素都不得缩放它。
					local holdOmegaMax = math.rad(Config.holdSpeedDeg)
					local tapOmegaMax = math.rad(TAP_SPEED_DEG)
					omegaCmd = -(f.ctrl or 0) * holdOmegaMax
					-- v6.13 单击脉冲平滑化：起步斜坡+收尾减速，消除 0→全速、全速→0 的瞬时突变
					-- 单击步进：以 TAP_SPEED_DEG 角速度平滑转完剩余 tapDeg（替代旧的瞬时跳 f.angle）
					if f.tapDeg and f.tapDeg ~= 0 then
						local s = (f.tapDeg > 0) and 1 or -1
						local tapOmega = f.tapOmega or 0
						-- 收尾线性减速：剩余角度进入减速窗口（当前角速度 × 0.08s）后，
						-- 目标角速度按 剩余/窗口 比例线性降到 0，避免全速→0 骤停产生轨迹拐点
						local decelDeg = math.deg(tapOmega) * 0.08
						local targetOmega = tapOmegaMax
						if decelDeg > 1e-6 and math.abs(f.tapDeg) < decelDeg then
							targetOmega = targetOmega * (math.abs(f.tapDeg) / decelDeg)
						end
						-- 起步斜坡：tapOmega 每帧向目标靠拢，变化不超过 rampMax（0→全速约 0.06s 爬升）
						local rampMax = (tapOmegaMax / 0.06) * math.max(dt, 1e-4)
						tapOmega = tapOmega + math.clamp(targetOmega - tapOmega, -rampMax, rampMax)
						local step = math.min(math.abs(f.tapDeg), math.deg(tapOmega) * math.max(dt, 1e-4))
						f.tapDeg = f.tapDeg - s * step
						if math.abs(f.tapDeg) < 0.05 then
							f.tapDeg = 0
							f.tapOmega = 0
						else
							f.tapOmega = tapOmega
						end
						omegaCmd = omegaCmd + s * math.rad(step / math.max(dt, 1e-4))
					end
					-- v18：记录角度推进前值（供停转检测广播 theta_stop）
					local angleBefore = f.angle
					f.angle = (f.angle or 0) + omegaCmd * dt
					-- v18：检测角度停止 → 广播 theta_stop（客户端替身立即停外推并刹车）。
					-- SetAttribute 值不变时客户端 GetAttribute 无法自行感知服务端已停转，
					-- 不广播则替身会按旧角速度继续外推滑行（松手后"滑一下"）。
					local angleDelta = math.abs(f.angle - angleBefore)
					if angleDelta < 1e-6 then
						if not f.notifiedThetaStop then
							M.RocketVisualEvent:FireAllClients({ rocket = rocket, kind = "theta_stop" })
							f.notifiedThetaStop = true
						end
					else
						f.notifiedThetaStop = false
					end
				end
				-- v3.4 问题1：圆心恒为世界原点；禁止用实时 Position/basePos 重算半径，杜绝绕行时
				--       "离中心越来越近"（半径随位置误差/插值漂移而缩小）。半径本身仍只由
				--       f.radiusCur 决定（起飞值→超速扩圈→回落收圈），见下方 v33 动态半径块。
				-- v33/v35：动态半径——速度以临界(GATE)为界，燃料期间高速在外圈、无燃料期间低速在内圈；
				--       燃料期间 v>GATE 才扩圈（临界后开始转移），无燃料期间提前于 GATE 收完（临界前转移完毕）。
				--       过渡为 smoothstep 时间插值，插值推进再叠加速度偏差调制（超得越多扩越快、
				--       接近临界收得越缓），即"中间平滑点与速度关联"。
				-- v35：动态半径按燃料状态分离：燃料期间 v>GATE 才扩圈（临界后开始转移）；
				--       无燃料期间提前收圈（v 回落到 GATE+lead 即开始收，v=GATE 时已收完，慢飘段全程在内圈）
				-- 2026-11-30：外扩阈值保持 400 studs/s（=曲线分界）。旧比较用严格的 >，
				-- 吃罐补速恰好到 400 时不会触发（等于不算）；改为 >=，并叠加吃罐后的 2.5s 外扩保持。
				local rcCfg = Config.radius or {}
				local gateV = (rcCfg.expandSpeedStuds or 400) / (Config.scaleStudsPerKm or 50)
				local baseR = f.radiusBase or f.radius or 1
				local farR = baseR * (rcCfg.farMult or 3)
				local leadV = rcCfg.leadV or 1.0
				local holdBoost = f._radiusHoldUntil and f.t < f._radiusHoldUntil
				local targetR = farR
				if f.phase == "accel" then
					-- 2026-12-01：带滞回的外扩锁存——速度在临界线附近抖动时不再反复重置过渡
					if (f.v or 0) >= gateV - 1e-6 or holdBoost then
						f._radiusOuter = true
					elseif (f.v or 0) < gateV - leadV then
						f._radiusOuter = false
					end
					targetR = f._radiusOuter and farR or baseR
				else
					if (f.v or 0) < gateV + leadV and not holdBoost then
						f._radiusOuter = false
					else
						f._radiusOuter = true
					end
					targetR = f._radiusOuter and farR or baseR
				end
				-- v44：扩圈 / 收圈**同一套**定长梯形转移——倾角形状完全一致
				-- （慢慢倾斜 → 中段保持 → 逐渐回正），只是目标方向不同。
				if targetR ~= f.radiusTo then
					f.radiusFrom = f.radiusCur or f.radiusTo or baseR
					f.radiusTo = targetR
					f.radiusT = 0
					f.radiusDur = math.max(f._restoreDur or rcCfg.transSeconds or 2.5, 0.3)
					f._restoreDur = nil
				end
				if (f.radiusT or 0) < 1 then
					f.radiusT = math.min((f.radiusT or 0) + dt / (f.radiusDur or 2.5), 1)
					f.radiusCur = f.radiusFrom + (f.radiusTo - f.radiusFrom) * trapEase(f.radiusT)
				else
					f.radiusCur = f.radiusTo
				end
				local radius = f.radiusCur or 1
				-- v38：径向移动速度 dRdt（studs/s）= radiusCur 帧间差分，供倾角按速度比计算；
				-- 带符号：扩圈>0 / 收圈<0 / 稳定=0 → 倾角目标同号（扩圈朝外、收圈朝内、稳定竖直）
				local dRdt = 0
				if f._prevR ~= nil then
					dRdt = (f.radiusCur - f._prevR) / math.max(dt, 1e-4)
				end
				f._prevR = f.radiusCur
				local rocketPos = Vector3.new(
					radius * math.cos(f.angle),
					basePos.Y + f.height * Config.scaleStudsPerKm,
					radius * math.sin(f.angle)
				)
				f._dbgRocketPos = rocketPos   -- v5.2 诊断：供命中日志打印（验证 AABB 重叠用）
				-- v28：物理驱动块（最小核心版）——真实火箭主部件向公式目标点推进：
				-- 每帧速度 = (目标公式点 - 当前物理位置) / dt 交物理引擎积分（客户端复制插值连续移动）。
				-- 重力侵蚀垂直分量：每帧垂直速度额外 + g·dt 抵消（重力 = workspace.Gravity stud/s²，积分间侵蚀）。
				-- 零速冻结（zeroForced）：水平停转 + 垂直悬停（仅补偿重力），维持"冻结"语义；
				-- 障碍减速窗口（hitSlowUntil）不需特判——f.height 已由 hitSlow 扣减，差商驱动自然减速。
				-- 限幅防首帧目标-当前位置巨大差导致飞窜（钳到 3000 stud/s）。
				local pvDrive = rocket.PrimaryPart or rocket:FindFirstChildWhichIsA("BasePart")
				if not pvDrive then pvDrive = rocket:FindFirstChild("CameraAnchor", true) or rocket:FindFirstChildWhichIsA("BasePart", true) end
				-- 客户端权威横移：分离后主件可能变，重新把网络所有权交给玩家
				if f.clientDrive and pvDrive and f._clientOwnerPart ~= pvDrive then
					pcall(function() pvDrive:SetNetworkOwner(player) end)
					f._clientOwnerPart = pvDrive
				end
				if not pvDrive then
					fwarn("[RocketDiag][drive] NO pvDrive! rocket=" .. tostring(rocket:GetFullName()))
				end
				if pvDrive then
					-- [RocketDiag] 临时诊断：前 30 帧打印驱动主件/装配体部件数/位置（定位"仅引擎起飞"）
					local diagSt = flightPhysicsStates[rocket]
					if diagSt then
						diagSt.diagFrames = (diagSt.diagFrames or 0) + 1
						if diagSt.diagFrames <= 30 then
							local conn = 0
							pcall(function() conn = #pvDrive:GetConnectedParts(true) end)
							local driven = 0
							for _, bd in ipairs(rocket:GetDescendants()) do
								if bd:IsA("BasePart") then driven = driven + 1 end
							end
							dfprint(string.format("[RocketDiag][drive] %d | pv=%s | conn=%d | driven=%d | posY=%.2f", diagSt.diagFrames, pvDrive:GetFullName(), conn, driven, pvDrive.Position.Y))
						end
					end

					-- v32：径向纠偏——用一个小径向速度把物理半径拉回 f.radius（圆心=世界原点）
					local radVX, radVZ = 0, 0
					do
						local ppx, ppz = pvDrive.Position.X, pvDrive.Position.Z
						local pr = math.sqrt(ppx * ppx + ppz * ppz)
						local err = radius - pr
						if math.abs(err) > 0.05 then
							local radMax = RADIAL_MAX
							if f.radiusTo and f.radiusT and f.radiusT < 1 and math.abs(f.radiusTo - (f.radiusFrom or f.radiusCur)) > 0.5 then
								radMax = rcCfg.transMaxV or 200
							end
							local v = math.clamp(err * RADIAL_K, -radMax, radMax)
							if pr > 1e-3 then
								radVX, radVZ = ppx / pr * v, ppz / pr * v
							else
								radVX, radVZ = math.cos(f.angle or 0) * v, math.sin(f.angle or 0) * v
							end
						end
					end
					local wantV
					if (f.fallT or 0) > 0 then
						-- v6.44：收尾窗口（结束判定计时已启动）优先于 zeroForced——自然减速归零时
						-- zeroForced 不会置 true（旧 v6.43 缓降挂在 zeroForced 分支内 → 从未触发：
						-- 仍悬停、无下落感、加速度归 0）。零速计时在走且减速段即下坠：按延续的
						-- 最后一刻理论减速加速度累积下落速度（m/s² ×scaleStudsPerKm/1000 = stud/s²），
						-- 上限 -80 stud/s；延续值过小给 10 stud/s² 保底保下落感。
						-- v7.0：fallT 由结束判定单点累计，此处只读防双倍下落
						local aStud = math.max(math.abs(f._lastAccelMs or 0) * (Config.scaleStudsPerKm or 50) / 1000, 10)
						-- v32：倒计时/收尾窗口内仍保留公转——玩家左右输入时按圆周切线绕行，直到传送归位
						wantV = Vector3.new(
							-math.sin(f.angle or 0) * (omegaCmd * radius) + radVX,
							-math.min(aStud * f.fallT, 80),
							math.cos(f.angle or 0) * (omegaCmd * radius) + radVZ
						)
					elseif f.zeroForced then
						f._wantVSm = nil   -- v6.35：解除冻结后重新建立平滑，防悬停→飞行衔接跳变
						-- v32：冻结/悬停期间仍保留公转——玩家左右输入时按圆周切线绕行，直到传送归位
						wantV = Vector3.new(
							-math.sin(f.angle or 0) * (omegaCmd * radius) + radVX,
							workspace.Gravity * dt,
							math.cos(f.angle or 0) * (omegaCmd * radius) + radVZ
						)
					else
						-- v6.40：速度直给驱动（替换位置误差伺服）——真正"给速度"而非"先定距离"：
						-- 垂直目标速度 = 公式速度 f.v(km/s)×scaleStudsPerKm(studs/s) + 重力侵蚀补偿；
						-- 水平目标速度 = 圆周切线方向 × 公转角速度×半径（r·ω，纯权威值无位置噪声）。
						-- 公式高度是公式速度的积分，引擎按该速度积分位置 = 公式高度天然对齐，
						-- 不再"追目标点"——旧伺服 (目标-当前)/dt 的逐帧过冲/回拉振荡正是
						-- 加速度差分乱跳的根源。撞击扣速作用于 f.v，目标速度随之连续下降，物理减速自然连续。
						-- 平滑仅压"速度目标突变"（起步/扣速/阶段切换），α=0.25 阻尼保留。
						local wantRaw = Vector3.new(
							-math.sin(f.angle or 0) * (omegaCmd * radius),
							(f.v or 0) * (Config.scaleStudsPerKm or 100) + workspace.Gravity * dt,
							math.cos(f.angle or 0) * (omegaCmd * radius)
						)
						local wantS
						if f._wantVSm then
							wantS = f._wantVSm + 0.25 * (wantRaw - f._wantVSm)
						else
							wantS = wantRaw
						end
						f._wantVSm = wantS
						-- v29：分量独立钳制（替代旧整体缩放 3000）——垂直单独 clamp 防起步瞬移/抖动，
						--      水平单独给宽松上限保留命令角速度对应切向速度，杜绝高空垂直速度大时
						--      整体缩放把水平旋转分量同步压小（"飞得越高旋转越慢"）。
						--      切线需求 = |omegaCmd|*r 远小于 cap，正常旋转不受限；cap 仅兜底起步巨大差。
						local hCap = math.max(300, math.abs(omegaCmd) * radius * 3 + 150)
						wantV = Vector3.new(
							math.clamp(wantS.X + radVX, -hCap, hCap),
							-- v31：放开垂直限速使物理能追上理论速度（理论峰值=f.vMax studs/s，旧 3000 钳制高等级追不上）；
							--      保留大兜底上限仅防起步瞬移/抖动（vCapY=峰值×2+1000，远小于起步误差爆炸量级）
							math.clamp(wantS.Y, -math.max(3000, (f.vMax or 0) * 200 + 1000), math.max(3000, (f.vMax or 0) * 200 + 1000)),
							math.clamp(wantS.Z + radVZ, -hCap, hCap)
						)
					end
					do
						local diagStW = flightPhysicsStates[rocket]
						if diagStW and diagStW.diagFrames and diagStW.diagFrames <= 10 then
							dfprint(string.format("[RocketDiag][want] %d | wantY=%.2f wantX=%.2f wantZ=%.2f v=%.3f phase=%s zero=%s", diagStW.diagFrames, wantV.Y, wantV.X, wantV.Z, f.v or 0, tostring(f.phase), tostring(f.zeroForced)))
						end
					end
					-- v28.4：整体同速驱动——不再只驱动主件：遍历父级火箭全部件设同一目标速度，
					-- 即使 weld 装配体未合并/跨 Stage 失效，每个零件都被驱动同速，整体协同升空（不再"仅引擎起飞"）；
					-- weld 生效时同一装配体设同值无副作用。Anchored 兜底解锁，防个别件残留锚定栓死。
					for _, d in ipairs(rocket:GetDescendants()) do
						if d:IsA("BasePart") then
							pcall(function()
								if d.Anchored then d.Anchored = false end
								if not f.clientDrive then d.AssemblyLinearVelocity = wantV end
							end)
						end
					end
					-- v30 拆分（修正）：火箭自转改为纯解析角速度驱动，与位置/上升速度完全分开——
					-- 每帧只设 AssemblyAngularVelocity(0, -omegaCmd, 0)，不写 CFrame、不读偏航误差，
					-- 自转速度严格 = 公转角速度的反向（即 -f.angle 变化率），与客户端相机补偿
					-- -camCompTheta 天然同源同步 → 镜头自动跟随火箭自转拍摄同一面。
					-- 公转（位置/omegaCmd/wantV 计算）原样未动；首帧已 PivotTo 摆正初始朝向，
					-- 物理积分按此角速度连续自转，无 CFrame 写入 → 不干扰物理、不抽搐。
					-- v30.3（修正）：自转改为闭环纠偏——物理角速度开环积分会与权威 θ 漂移/滞后，
					-- 造成自转与公转搭配不好。现以权威 θ 推算目标偏航（-Z 恒指向圆心），
					-- 每帧读物理实际偏航与目标误差，叠加到角速度上平滑拉回（P 控制）。
					-- 仍纯解析驱动、不写 CFrame；无误差时角速度= -omegaCmd，与相机 -camCompTheta
					-- 天然同源同步 → 镜头自动跟随火箭自转拍摄同一面。
					-- v6.47（根治 v6.46 仍偏快）：彻底开环——自转角速度严格 = -公转角速度。
					-- 死区版仍每帧读物理偏航算误差：物理步进低频时稳态 err 会出死区持续叠加，
					-- 且 ToEulerAnglesYXZ 每圈 ±π 回绕仍会在边界触发满幅 corr，表现为自转忽快。
					-- 开环后输出即命令，与物理频率、偏航读取、回绕完全解耦，数学上严格同速；
					-- 首帧摆正已保证初始相位，稳态仅剩固定物理延迟差（<1°），视觉不可见。
					-- v43：倾角 = **速度比**取反正切，两个方向独立控制：
					--   ① 左右（切向）速度 vTan = ω×r / 上下速度 vUp → 绕**径向轴**倾斜（转向时朝运动方向压）
					--   ② 外扩/内缩（径向）速度 vRad / vUp      → 绕**切向轴**倾斜（扩圈朝外、收圈朝内）
					-- 左右方向随圆周角实时旋转（在圆圈上跑），不设速度门槛；径向仍只在临界速度以上。
					-- 目标轻低通 + P 控制（速率上限）→ 松手/收圈到位后平滑回正。
					local tiltRadRate, tiltLatRate = 0, 0
					-- v63（用户拍板）：起飞保护期内**一律不倾斜**。
					-- 旧版只把 ctrlLive 门控为 0，但 targetRad/targetLat 的 P 控制仍在跑，
					-- 且 vUp 保底只有 1e-3 → atan(vTan/1e-3) 直接爆到 90°，表现为“一离地就斜着”。
					local tiltUnlocked = (f.height or 0) * (Config.scaleStudsPerKm or 100) >= (f.inputLockH or Config.inputLockThreshold or 6)
					if tiltUnlocked then
					do
						local targetRad, targetLat = 0, 0   -- v64：必须先初始化！低等级火箭 v<=gateV 时 targetRad 不会被赋值，nil 会让整帧推进抛错（HUD/速度/高度/相机全停）
						local sinA, cosA = math.sin(f.angle or 0), math.cos(f.angle or 0)
						local dirOut = Vector3.new(cosA, 0, sinA)    -- 径向（朝圆外）
						local dirTan = Vector3.new(-sinA, 0, cosA)   -- 切向（角度增大方向）
						-- v63：vUp 保底 30 studs/s——旧值 1e-3 会让 atan(vTan/1e-3) 直接爆到 90°（“一离地就斜”）
						local vUp = math.max((f.v or 0) * (Config.scaleStudsPerKm or 100), 30)
						-- v43（用户拍板）：左右倾斜**不再设临界速度门槛**——旧版被 gateV（8km/s）卡死，
						-- 低等级火箭永远不倾斜（用户实测“左右移动没有倾斜”）。玩家给了角速度，
						-- 线速度 = ω×r，方向随圆周角实时旋转（在圆圈上跑，倾角方向也跟着转）。
						-- v48（用户拍板）：倾角只跟**玩家主动按住的方向**，不吃单击/颠簸的角速度脉冲——
						-- 云朵颠簸要让火箭“看得见地颤”，但不能顺带把机身压歪（否则看着像主动转向）。
						-- v55（用户拍板）：倾斜必须绑定“实际可移动”状态——起飞保护期（未跨过
						-- inputLockThreshold 高度）内 omegaCmd 被门控为 0，火箭根本不转圈，但 f.ctrl
						-- 已被置值 → 旧逻辑刚起飞按方向就倾斜（用户实测“还没法移动就斜了”）。
						-- 有效输入与 omegaCmd 同源门控：解锁前一律按 0 处理。
						local ctrlLive = 0
						if (f.height or 0) * (Config.scaleStudsPerKm or 100) >= (f.inputLockH or Config.inputLockThreshold or 6) then
							ctrlLive = (f.ctrl or 0)
						end
						-- v56（用户拍板）：单击可倾斜但小于长按——倾斜按"实际生效按住角速度"缩放：
						-- 按住成熟度 holdW = min(1, 已按住时长 / tiltHoldRamp)。长按 0.25s 后倾斜爬满
						-- （与旧行为一致），单击按住极短 → holdW 很小 → 倾斜明显更小。
						-- 有效角速度 = holdW×holdSpeedDeg：按得越久转得越快、倾斜越大（与角速度同源）。
						local holdW = 1
						if f.pressT then
							holdW = math.min(1, (os.clock() - f.pressT) / (Config.tiltHoldRamp or 0.25))
						end
						local vTan = -ctrlLive * holdW * math.rad(Config.holdSpeedDeg or 60) * radius
						targetLat = math.clamp(math.atan(vTan / vUp), -TILT_MAX, TILT_MAX)
						-- 径向（外扩/内缩）倾角仍只在临界速度以上（扩圈本身也只在 gateV 以上发生）
						if (f.v or 0) > gateV then
							targetRad = math.clamp(math.atan((dRdt or 0) / vUp), -TILT_MAX, TILT_MAX)
						end
						-- v52：气流颠簸不再动圆周位置、也不叠本体抖动（jitA/jitB 恒为 0），
						-- 撞云镜头抖动由客户端 CameraShake 承接。
						-- 目标轻低通：收圈时 radiusCur 直接跟速度映射，dRdt 会跳，先抹平再进 P 控制
						f._tiltRadSm = f._tiltRadSm and (f._tiltRadSm + 0.25 * (targetRad - f._tiltRadSm)) or targetRad
						f._tiltLatSm = f._tiltLatSm and (f._tiltLatSm + 0.25 * (targetLat - f._tiltLatSm)) or targetLat
						local up = pvDrive.CFrame.UpVector
						local radNow = math.asin(math.clamp(up:Dot(dirOut), -1, 1))
						local latNow = math.asin(math.clamp(up:Dot(dirTan), -1, 1))
						-- P 控制 + 速率上限；回正方向（目标绝对值变小）放宽上限，保证跟得上收圈/停车
						local function tiltRateOf(target, now)
							local err = target - now
							local cap = (math.abs(target) < math.abs(now)) and TILT_RETURN_RATE or TILT_MAX_RATE
							return math.clamp(err * TILT_K, -cap, cap)
						end
						tiltRadRate = tiltRateOf(f._tiltRadSm, radNow)
						tiltLatRate = tiltRateOf(f._tiltLatSm, latNow)
						if f._tiltFrozenUntil and (f.t or 0) < f._tiltFrozenUntil then
							tiltRadRate, tiltLatRate = 0, 0
						end
						f._tiltDbg = { dRdt = dRdt, vUp = vUp, targetRad = f._tiltRadSm, targetLat = f._tiltLatSm, radNow = radNow, latNow = latNow }
					end
					else
						f._tiltRadSm, f._tiltLatSm = 0, 0
					end
					-- v52（用户拍板）：不要本体抖动——jitA/jitB 恒为 0，火箭运动完全不受扰，
					-- 撞云反馈由客户端 CameraShake 镜头抖动承接（横向为主）。
					local jitA, jitB = 0, 0
					-- v68（关键）：姿态改由 AlignOrientation 刚性约束控制（分离后重力拽倒的根治）。
					-- 目标 CFrame = 台上 yaw + 转向倾斜（f._tiltLatSm/_tiltRadSm，仍由下方 P 控制算出）。
					-- 角速度全部归零：否则会与约束互相抵消（旧实现正是压不住倾倒的原因）。
					-- v73：恢复自转——偏航随公转角变化（台上初始朝向 + 公转反向旋转）；
					-- 约束每帧驱动姿态，客户端相机按火箭偏航做刚体跟随。
					local spinYaw = (f.spinYaw0 or 0) - ((f.angle or 0) - (f.angle0 or 0))
					do
						local ao = pvDrive:FindFirstChild("ZZPoseAlign")
						if ao and not f.clientDrive then
							local sinP, cosP = math.sin(f.angle or 0), math.cos(f.angle or 0)
							local dirOut = Vector3.new(cosP, 0, sinP)    -- 径向（朝圆外）
							local dirTan = Vector3.new(-sinP, 0, cosP)   -- 切向
							local base = CFrame.Angles(0, spinYaw, 0)
							local tiltCF = CFrame.fromAxisAngle(dirOut, f._tiltLatSm or 0)
								* CFrame.fromAxisAngle(-dirTan, f._tiltRadSm or 0)
							ao.CFrame = tiltCF * base
						end
					end
					-- 性能：整枚火箭是同一装配体，AssemblyAngularVelocity 写主部件即作用于全装配；
					-- 客户端权威横移时姿态由客户端 CFrame 决定，服务端不写
					if pvDrive and not f.clientDrive then
						pvDrive.AssemblyAngularVelocity = Vector3.zero
					end
					-- v73：广播实际自转偏航（无界、永不 ±π 回绕），供需要时参考
					rocket:SetAttribute("RocketSpin", spinYaw)
				-- 客户端权威横移：旧的 RocketTheta / RocketVelT 广播已废弃（客户端不再读取）
				-- v16：广播权威公式高度（km）供客户端视觉替身补间渲染（与 RocketTheta 同走复制管线），
				-- 替身据此在本地平滑摆位，彻底消除 Anchored 每帧 PivotTo 复制离散导致的抽搐
				rocket:SetAttribute("RocketHeight", f.height)
				-- v7.4：广播瞬时高度速度（km/s，解析差分）——客户端速度目标直读本值，不再从广播
				-- 差分估算。差分估算受复制间隔波动污染：加速段速度越快、每跳越大，dtB 抖动让
				-- velTargetH 忽高忽低，客户端 velH 低通追不上 → errH 持续积累被微校正拉回 → 升级越高
				-- 抽搐越重。广播解析瞬时速度后，客户端积分与权威轨迹严格同步，只有复制阶梯残留。
				-- 首帧保护：新飞行第一帧（f.t<dt）直接以当前高度为基准，速度广播从 0 起步，
				-- 避免旧飞行残留 _lastH 导致 velHkm 巨大负值把客户端替身瞬间拉偏
				if not f._lastH or (f.t or 0) < dt then f._lastH = f.height end
				local velHkm = (f.height - f._lastH) / math.max(dt, 1e-4)
				f._lastH = f.height
				-- v25：vh 轻低通（0.4 新值 + 0.6 旧值），吸收服务端帧 dt 波动（os.clock 抖动）
				-- 造成的解析差分毛刺；保持整体跟手，只削高频抖动
				f._velHSm = f._velHSm and (f._velHSm * 0.6 + velHkm * 0.4) or velHkm
				rocket:SetAttribute("RocketVelH", f._velHSm)
				-- v27：非公式干扰窗口标记（障碍 hitSlow 减速窗口 / zeroForced 零速冻结）——
				-- 客户端收到 true 时切换为"跟随广播高度"模式（指数 20/s 平滑跟回），避免本地
				-- 公式模拟在扣速/冻结期间持续偏离权威；窗口结束恢复公式模式。同帧不变由引擎去重
				rocket:SetAttribute("RocketSlowActive",
					(f.zeroForced and true or false))
				-- v21：火箭碰撞箱改用公式位置（服务端不再移动真实火箭，GetBoundingBox 原地失效）：
				-- 中心 = 公式摆位点 rocketPos + 一次性量取的"几何中心-主部件"偏移（f.rot 朝向飞行全程
				-- 不变，偏移为世界系恒定值）；尺寸 = 起飞时量取的包围盒 Size。失败时用公式点+默认盒兜底。
				-- v36：检测体 = 竖直圆柱（XZ 圆 + Y 区间）。旧 AABB 的两个硬伤：
				--   ① 尺寸只在起飞时量一次，**分离后不更新**（飞一半还在用整枚箭的盒子）；
				--   ② AABB 随自转膨胀（细长箭体转 45° 时宽 √2 倍）→ “没碰到也扣速”。
				-- 圆柱对绕 Y 轴自转完全不变；基准点用**物理实际位置**（视觉就是它），不用公式点。
				rocket:SetAttribute("RocketHeight", f.height)
				rocket:SetAttribute("RocketRadius", f.radiusCur or f.radius)
				rocket:SetAttribute("RocketTiltLat", f._tiltLatSm or 0)
				rocket:SetAttribute("RocketTiltRad", f._tiltRadSm or 0)
				-- v21：火箭碰撞箱...
				local rBasePos
				if f.clientDrive then
					local rawAngle = math.atan2(pvDrive.Position.Z, pvDrive.Position.X)
					local prev = f._clientAngle
					local maxRate = math.rad(220)
					if prev and dt > 0 then
						local delta = (rawAngle - prev + math.pi) % (2 * math.pi) - math.pi
						local maxDelta = maxRate * dt
						if math.abs(delta) > maxDelta then
							f._clientAngle = prev + (delta > 0 and maxDelta or -maxDelta)
							f._clientViolations = (f._clientViolations or 0) + 1
						else
							f._clientAngle = rawAngle
						end
					else
						f._clientAngle = rawAngle
					end
					local rr = f.radiusCur or f.radius or 51
					f.angle = f._clientAngle   -- 分离段/属性广播跟随客户端实际角度
					local by = (f.basePos and f.basePos.Y) or 0
					rBasePos = Vector3.new(rr * math.cos(f._clientAngle), by + (f.height or 0) * (Config.scaleStudsPerKm or 50), rr * math.sin(f._clientAngle))
				else
					rBasePos = pvDrive and pvDrive.Position or rocketPos
				end
						-- v40：火箭检测体优先多碰撞箱（Hitbox* 多盒），无则回退 v36 圆柱
						if not f._rShapeKind then
							local kind, a, b, c = measureRocketShapes(rocket, rBasePos)
							f._rShapeKind = kind
							if kind == "boxes" then
								f._rocketBoxes = a
							else
								f._cylR, f._cylOffY, f._cylH = a, b, c
							end
						end
				-- v6.55：GeneratedObstacles 开房一次性生成、飞行期间静态，障碍检测改为静态缓存——
				-- 首帧 buildObstacleCache 量取全部检测盒，之后每帧仅纯数学 AABB 遍历（消除每帧
				-- collectObstacles + FindFirstChild/GetBoundingBox 引擎调用，卡顿根因修复）
				local obstacleFolder = workspace:FindFirstChild("GeneratedObstacles")
				-- 2026-11-29：客户端权威横移时，几何命中改由客户端视觉位置上报（HitEvent），
				-- 服务端不再用复制延迟的旧位置二次判定（旧逻辑导致漏判/幽灵撞击/延迟命中）。
				if obstacleFolder and (not f.clientDrive or f.testMode) then
					if not obstacleCache then
						local c0, b0, m0 = buildObstacleCache()
						obstacleCache, obstacleBuckets, obByInst = c0, b0, m0
					end
					if obstacleCache and obstacleBuckets then
						-- v6.55b：高度带粗筛——只遍历火箭所在分桶的障碍（桶覆盖登记保证不漏检）
						-- v40：多盒模式遍历所有盒所在桶（去重），圆柱回退用基准中心桶
						local rBuckets = {}
						if f._rShapeKind == "boxes" then
							for _, rb in ipairs(f._rocketBoxes or {}) do
								rBuckets[math.floor((rBasePos.Y + rb.center.Y) / OBSTACLE_BUCKET_STUDS)] = true
							end
						else
							rBuckets[math.floor((rBasePos.Y + (f._cylOffY or 0)) / OBSTACLE_BUCKET_STUDS)] = true
						end
						for _rbKey in pairs(rBuckets) do
						local bucket = obstacleBuckets[_rbKey]
						if bucket then
						for _, ob in ipairs(bucket) do
							-- 防御：实例被移除/销毁则跳过（缓存为静态快照，正常运行不会发生）
							if not ob.inst or not ob.inst.Parent or ob.active == false then continue end
							-- v46：类型分派——循环只负责“几何命中 + 冷却”，效果全在 OBSTACLE_KINDS 的 handler 里
							local kdef = OBSTACLE_KINDS[ob.kind]
							if kdef then
								if kdef.continuous then
									if rocketShapesHit(f, rBasePos, ob.boxes) then kdef.tick(player, f, ob, dt) end
								elseif f.t - f.lastHit > (kdef.cooldown or OBSTACLE_HIT_CD) then
									if rocketShapesHit(f, rBasePos, ob.boxes) then
										if f.testMode then
											-- 测试：障碍只记命中，不扣速/不掉级；罐子记吃到并隐藏
											f.lastHit = f.t
											if not ob.testHit then
												ob.testHit = true
												ob.active = false   -- 测试：同一障碍只处理一次，防止冷却后重复音效/重复减速
												if (ob.kind == "fuel" or ob.kind == "fueltank") then
													f.testTankCollected = (f.testTankCollected or 0) + 1
													if ob.inst then
														for _, d in ipairs(ob.inst:GetDescendants()) do
															if d:IsA("BasePart") or d:IsA("Decal") or d:IsA("Texture") then
																pcall(function() d.Transparency = 1 end)
															end
														end
														if ob.inst:IsA("BasePart") then ob.inst.Transparency = 1 end
													end
												else
													f.testHits = (f.testHits or 0) + 1
													if Config.testRun.logHits then
														fprint(string.format("[T-HIT] h=%.1fkm angle=%.0f", f.height, math.deg(f.angle or 0) % 360))
													end
													-- 只有障碍播撞击音；吃罐不播撞击音，也不走减速表现
													M.NotifyEvent:FireClient(player, { type = "hit", soft = true, reduction = 0, reductionMs = 0 })
												end
											end
										else
											kdef.hit(player, f, ob)
										end
								end
							end
						end
						end
						end
					end
				end
				end
				-- v5：workspace.Clouds 下无 Hitbox 的云朵走 AABB 兜底（v5.2 改 cloudAabbBox 取放大检测盒）
				for _, inst in ipairs(userCloudsAABB) do
					if not inst or not inst.Parent then continue end
					-- v6.55c：复用一次性量取的检测盒，未命中缓存（新放置）才实时查询兜底
					local ck = userCloudBoxes[inst]
					local center, size
					if ck then
						center, size = ck.center, ck.size
					else
						center, size = cloudAabbBox(inst)
						userCloudBoxes[inst] = { center = center, size = size }
					end
						if rocketShapesHit(f, rBasePos, { { center = center, size = size } }) then
						applyAabbHit(player, f, inst, true, true)   -- v5.2：Part 云朵也护体
					end
				end
				-- v5.1：有 Hitbox 的云朵同样做 AABB 兜底——飞行中火箭所有 Part 被置 CanCollide=false 且由
				-- 高速 AssemblyLinearVelocity 物理驱动，物理 Touched 可能因穿透/接触检测不可靠而漏触发；
				-- AABB 与 Touched 共用 f.lastHit 冷却（0.8s）防双扣，谁先命中谁生效
				for inst in pairs(cloudTouchedSet) do
					if not inst or not inst.Parent then continue end
					-- v6.55c：优先用构建缓存时的检测盒（零引擎调用），新绑定云朵才实时查询兜底
					local ck = cloudTouchedBoxes[inst]
					local center, size
					if ck then
						center, size = ck.center, ck.size
					else
						center, size = cloudAabbBox(inst)
						cloudTouchedBoxes[inst] = { center = center, size = size }
					end
						if rocketShapesHit(f, rBasePos, { { center = center, size = size } }) then
						applyAabbHit(player, f, inst, true, true)
					end
				end
				-- 测试：按火箭实际高度统计经过/绕过；罐子吃到/漏掉
				if f.testMode then
					local rocketY = rBasePos.Y
					for _, ob in ipairs(obstacleCache or {}) do
						if not ob.testPassed and ob.inst and ob.inst.Parent then
							local maxY = -math.huge
							for _, b in ipairs(ob.boxes or {}) do
								local top = b.center.Y + b.size.Y * 0.5
								if top > maxY then maxY = top end
							end
							if maxY > -math.huge and rocketY > maxY + 2 then
								ob.testPassed = true
								if not ob.testHit then
									if (ob.kind == "fuel" or ob.kind == "fueltank") then
										f.testTankMissed = (f.testTankMissed or 0) + 1
									else
										f.testPassed = (f.testPassed or 0) + 1
									end
								end
							end
						end
					end
				end
				-- 测试：飞到固定高度、且所有障碍/罐都经过后结束；命中率按经过数
				local obsEnc = (f.testHits or 0) + (f.testPassed or 0)
				local tankEnc = (f.testTankCollected or 0) + (f.testTankMissed or 0)
				if f.testMode
					and f.height >= (f.testHeightEnd or Config.testRun.heightKm or 100)
					and obsEnc >= (f.testObstacleTotal or 0)
					and tankEnc >= (f.testTankTotal or 0) then
					local hits = f.testHits or 0
					local passed = f.testPassed or 0
					local encounters = hits + passed
					local rate = encounters > 0 and (hits / encounters * 100) or 0
					local obsTotal = f.testObstacleTotal or 0
					local actualDensity = obsTotal / math.max(f.testHeightEnd or 1, 1)
					local tankTotal = f.testTankTotal or 0
					local tankGot = f.testTankCollected or 0
					local pickup = tankTotal > 0 and (tankGot / tankTotal * 100) or 0
					fprint(string.format("[T] speed=%d density=%.2f actualDensity=%.2f height=%.0fkm obstacles=%d hits=%d passed=%d encounters=%d rate=%.2f%% tanks=%d/%d pickup=%.1f%% seed=%d",
						f.testSpeed or 0, f.testDensity or 0, actualDensity, f.testHeightEnd or 0, obsTotal, hits, passed, encounters, rate, tankGot, tankTotal, pickup, f.testSeed or 0))
					M.NotifyEvent:FireClient(player, { type = "log", msg = string.format("测试结束：%d/%d = %.1f%%，罐 %d/%d", hits, encounters, rate, tankGot, tankTotal) })
					endFlight(player, profile, f.height)
					return
				end
				if not profile.flying then return end
				-- v7.0：结束判定分情况——
				-- 有燃料期间（phase=="accel"）：速度≤0 且物理停 → 下坠计时，下落速度
				--   （减速慢飘加速度 × 下落时间）超过 Config.criticalFallSpeed 即结束并结算；
				--   取消旧"有燃料期间速度归零不结束"豁免（加速段撞障碍被扣到 0 时物理仍在爬升，
				--   不满足下坠条件，天然不会误结算）。
				-- 燃料用完（phase=="decel"）：恢复原时间判断——速度≤0 且物理停持续
				--   Config.flightEndDelay 秒即结算；加速度沿用新方案（_lastDecelAccelMs 按 scaleStudsPerKm 换算 stud/s²，保底 10），
				--   下坠驱动/加速度显示与物理下坠路径一致。
				-- 2026-11-30：最后一刻吃罐/分离触发后 1s 内不允许结束（让效果真正发生），
				-- 否则零速计时一到就直接结算，罐子/分离看起来“完全没效果”。
				-- 2026-11-30（用户拍板）：不再等“物理停住”。减速曲线会延伸出负速度（火箭沿曲线下坠），
				-- 连续负速度超过 flightEndDelay 秒即结束传送；在这之前都算飞行阶段（UI/天空盒不变）。
				if f._endHoldUntil and f.t < f._endHoldUntil then
					f.fallT = 0
				elseif (f.v or 0) < 0 then
					f.fallT = (f.fallT or 0) + dt
					if f.fallT >= (Config.flightEndDelay or 1.5) then
						endFlight(player, profile, f.height)
						return
					end
				else
					f.fallT = 0
					f.fallVel = 0
					f.zeroSpeedTimer = 0   -- 兼容遗留引用，不再驱动结束
				end
				if not profile.flying then return end
				-- 同步 3D（v28 物理驱动版）：真实火箭由 AssemblyLinearVelocity 差商驱动向公式点靠拢，
				-- 垂直分量有 3000 stud/s 钳制（v29 防起步瞬移/抖动），高等级理论速度 100×vMax 超钳制时
				-- 物理位置会追不上公式高度 → HUD 若取公式高度 f.height 会显示虚高（用户红线：必须真实）。
				-- 修正：显示高度 = 物理实际爬升（真实火箭 PrimaryPart.Y − 起飞基准Y 换算，
				-- 1km=scaleStudsPerKm studs），低通平滑去物理噪声；物理缺失时兜底用公式高度
				local physPart = rocket.PrimaryPart or rocket:FindFirstChildWhichIsA("BasePart")
				if physPart then
					if not f._basePhysY then f._basePhysY = physPart.Position.Y end
					f._physKm = math.max(0, (physPart.Position.Y - f._basePhysY) / (Config.scaleStudsPerKm or 100))
					local physY = physPart.Position.Y
					local rawVel = (physY - (f._physPrevY or physY)) / math.max(dt, 1e-4)
					f._physPrevY = physY
					f._physPrevVelSm = f._physVelSm   -- v31：记录上一帧平滑速度，供物理加速度差分
					-- v6.34：速度低通 0.2→0.15 更平滑（消除物理引擎位置噪声，缓解 HUD 速度/加速度抖动）
					f._physVelSm = (f._physVelSm and (f._physVelSm + 0.15 * (rawVel - f._physVelSm))) or rawVel
				else
					f._physKm = math.max(0, f.height)
					local rawVel = (rocketPos.Y - (f._physPrevY or rocketPos.Y)) / math.max(dt, 1e-4)
					f._physPrevY = rocketPos.Y
					f._physPrevVelSm = f._physVelSm   -- v31：记录上一帧平滑速度，供物理加速度差分
					f._physVelSm = (f._physVelSm and (f._physVelSm + 0.15 * (rawVel - f._physVelSm))) or rawVel
				end
				-- v41（用户拍板）：HUD 加速度直接用**物理真实加速度**——取物理速度在 0.25s 窗口内的差分，
				-- studs/s² → m/s²（×1000/scaleStudsPerKm）映射后再低通平滑；不再用理论公式值。
				local accelMs = 0
				do
					local hist = f._accHist
					if not hist then hist = {}; f._accHist = hist end
					hist[#hist + 1] = { t = f.t, v = (f._physVelSm or 0) }
					while #hist > 2 and (f.t - hist[1].t) > 0.25 do table.remove(hist, 1) end
					local rawAcc = 0
					if #hist >= 2 then
						local a, b = hist[1], hist[#hist]
						local dtw = b.t - a.t
						if dtw > 0.06 then rawAcc = (b.v - a.v) / dtw end
					end
					local mapped = rawAcc * (1000 / (Config.scaleStudsPerKm or 100))
					-- 平滑：0.25s 窗口已去噪，再叠一层低通防逐帧抖字
					f._accelMsSm = f._accelMsSm and (f._accelMsSm + 0.35 * (mapped - f._accelMsSm)) or mapped
					accelMs = f._accelMsSm
					-- 已停稳（物理速度≈0）时加速度就是 0：否则停住那一帧的差分会在 HUD 上冲出一个 -250 的大数
					if (f._physVelSm or 0) <= PHYS_STOP_V then f._accelMsSm = 0; accelMs = 0 end
				end
				-- v3：世界最高纪录：当前高度突破时更新（初值 Config.worldBestHeight）
				if not f.testMode and f.height > worldBestHeight then
					worldBestHeight = f.height
					Config.worldBest[WORLD_IDX] = f.height
				end
				-- v76：到达本世界高度上限 → 结束飞行并传送到下一世界场景
				-- 上限按世界配置（Config.maxHeightKm，默认 400km），目标场景 Config.nextWorldScene
				-- v80：判定同时看公式高度与物理真实高度（物理可能滞后），任一超限即触发；并打日志便于确认
				local limitKm = Config.maxHeightKm or 400
				local curKm = math.max(f.height or 0, f._physKm or 0)
				if not f._worldLimitFired and curKm >= limitKm and Config.worldLimitTransferEnabled then
					f._worldLimitFired = true
					local targetScene = Config.nextWorldScene
					fprint(string.format("[WorldPortal] 到达世界高度上限 %.1fkm（当前 %.1fkm）→ 结束飞行并传送到 %s", limitKm, curKm, tostring(targetScene)))
					task.delay(0.05, function()
						pcall(function() endFlight(player, profile, f.height) end)
						task.wait(0.9)
						pcall(function()
							if M.teleportPlayerToWorld then
								local okT, errT = M.teleportPlayerToWorld(player, targetScene)
								if not okT then
									fwarn("[WorldPortal] 传送失败: " .. tostring(errT))
									if M.NotifyEvent then
										M.NotifyEvent:FireClient(player, { type = "log", msg = tostring(errT) })
									end
								end
							else
								fwarn("[WorldPortal] M.teleportPlayerToWorld 未注册（WorldPortal 未装配）")
							end
						end)
					end)
				end
				-- 推送 HUD 数据（v3：速度/加速度均为 m/s 体系，两位小数由客户端格式化；
				-- 加速度为瞬时值：对速度公式求导，加速段正、减速段负，随高度曲线实时变化）
				-- 单位换算：内部 studs/s → m/s 系数 = 1000/scaleStudsPerKm；km/h = m/s ×3.6
				-- v31：速度/加速度全部取物理真实值，不再用公式微分（公式值虚高且旧换算系数错）。
				-- 单位口径：studs↔m/km 均由 Config.scaleStudsPerKm 派生（勿写死倍数）
				
				-- v6.40：加速度已为理论公式（上方计算），碰撞窗口不再钳负值——减速段燃料耗尽
				-- 的自然负加速度照常显示，撞击不改变理论曲线。
				-- v6.19 校准日志（低频，默认每 60 帧打印一次；可临时把 60 改 1 提高频率）：
				-- 输出 HUD 推送的 height/km、heightStuds（1km=scaleStudsPerKm studs）、speedMs，
				-- 供 Studio 实测对照"当前高度"显示与火箭视觉实际高度（studs）是否一致。
				-- v6.23：显示高度 = 物理实际爬升（prev.Y − basePos.Y 换算，1km=scaleStudsPerKm studs），
				--        与场景 studs 严格一致；低通平滑去物理噪声；物理缺失时兜底用公式高度
				local physKm = f._physKm or math.max(0, f.height)
				f._physKmSm = (f._physKmSm and f._physKmSm + 0.2 * (physKm - f._physKmSm)) or physKm
				-- 显示高度 = 物理实际爬升（真实值，不封顶；v7 曾截断到 maxHeightKm=400，已按用户要求移除）
				local hudH = math.max(0, f._physKmSm)
				f._hudDbgN = (f._hudDbgN or 0) + 1
				-- v3.5：飞行实时到账（不等结算）——按实时高度算累计应到账收益，增量直接累进
				-- profile.money / profile.exp；credited* 记录本帧已入账累计。高度单调不减，
				-- 累计应到账只增不减，不会闪回；中途退出/脱离时已入账收益随 profile 保留。
				local nowCoin = f.testMode and 0 or round2(math.floor(f.height * 100 + 0.5) / 100 * Config.coinPerDistance * rebirthCoinMult(profile))
				local nowExp = f.testMode and 0 or round2(math.floor(f.height * 100 + 0.5) / 100 * Config.expPerDistance * rebirthExpMult(profile))
				local rawCoin = 0   -- v9.1：当前帧新增收益（AddMoney 前缀"+当前收益"显示口径）
				local gained = false
				if nowCoin > f.creditedMoney then
					rawCoin = nowCoin - f.creditedMoney
					-- v9：飞行中不再实时入账 money（只累计应得，结算一次性入账），hud 的 money 保持飞行前总额
					f.creditedMoney = nowCoin
					gained = true
				end
				if nowExp > f.creditedExp then
					profile.exp += (nowExp - f.creditedExp)
					f.creditedExp = nowExp
					gained = true
				end
				if gained then
					M.checkLevelUp(profile)   -- 实时到账后刷新等级（幂等：只升不降，不重复累加）
				end
				M.NotifyEvent:FireClient(player, {
					type = "hud",
					height = hudH,
					heightStuds = hudH * (Config.scaleStudsPerKm or 100),   -- v6.17：临时双单位——km 对应 studs（1km=scaleStudsPerKm studs）
					realSpeedStuds = math.max(0, f._physVelSm or 0),   -- v6.24：物理实际爬升速度（studs/s，物理停止判定/客户端对齐用）
					speed = (f.v or 0) * (Config.scaleStudsPerKm or 100),   -- v10.0：当前状态速度（studs/s，积分权威值，撞击突变即时反映）
					speedMs = (f.v or 0) * 1000,   -- v10.0：当前状态速度 m/s（f.v 单位 km/s → ×1000）
					accelMs = accelMs,   -- v6.40：理论公式加速度（m/s²，加速段正/减速段负，不掺碰撞）
					coin = nowCoin,
					coinRaw = rawCoin,
					coinMult = coinMult,
					exp = nowExp,
					money = profile.money,
					level = profile.level,
					levelExp = profile.exp,
					levelNeed = Config.levelExp[math.min(profile.level + 1, Config.maxLevel)],
					worldBest = worldBestHeight,
					bestHeight = profile.bestHeight,   -- v3修复：玩家个人当前世界最高纪录（客户端 hudMaxH 实时更新用）
					fuelTotal = f.fuelTotalMax or f.fuelTime,   -- v41：分母恒为本局初始燃料时间
					fuelLeft = f.testMode and (f.fuelTotalMax or f.fuelTime) or math.max(0, f.fuelTime - f.t),   -- v3：剩余燃料时间（测试不消耗，恒满）
					-- v59：外扩比例 0（内圈）~ 1（最外围）——客户端气流摩擦特效按它渐强/渐弱
					radiusRatio = (function()
						local bR = f.radiusBase or f.radius or 1
						local fR = bR * (((Config.radius or {}).farMult) or 3)
						return math.clamp(((f.radiusCur or bR) - bR) / math.max(fR - bR, 1), 0, 1)
					end)(),
					flying = true,
				})
			end
			end)
			if not ok then
				fwarn("[RocketIncremental] 飞行推进帧异常（已跳过该帧）: " .. tostring(err))
				M.NotifyEvent:FireClient(player, { type = "log", msg = "飞行推进异常（已跳过该帧）: " .. tostring(err) })
			end
		end
	end
	-- v45（用户拍板）：高度条要展示其他玩家的头像与位置——每 0.25s 广播一次所有飞行中玩家的高度
	flyersAcc = flyersAcc + dt
	if flyersAcc >= 0.25 then
		flyersAcc = 0
		local list = {}
		for p2, pr2 in pairs(M.profiles) do
			local f2 = pr2.flying
			if f2 and p2.Parent then
				list[#list + 1] = { userId = p2.UserId, height = f2.height or 0 }
			end
		end
		-- 没人飞了就再发一次空表清场，之后不再空转
		if #list > 0 or flyersHadAny then
			flyersHadAny = (#list > 0)
			M.NotifyEvent:FireAllClients({ type = "flyers", list = list })
		end
	end
end)
-- ==================== 事件绑定 ====================
M.LaunchEvent.OnServerEvent:Connect(function(player, launchCoeff)
	local ok, err = pcall(function()
		local c = tonumber(launchCoeff) or Config.launchCoeffMin
		c = math.clamp(c, Config.launchCoeffMin, Config.launchCoeffMax)
		startFlight(player, c)
	end)
	if not ok then
		fwarn("[RocketIncremental] [Server] 事件处理异常: " .. tostring(err))
		M.NotifyEvent:FireClient(player, { type = "log", msg = "[服务端错误] " .. tostring(err) })
	end
end)
M.StopEvent.OnServerEvent:Connect(function(player)
	local ok, err = pcall(function()
		local profile = M.getProfile(player)
		local f = profile.flying
		if not f then return end
		-- 2026-12-01：三档按钮已废弃，StopEngine 只保留“停止并结算”
		endFlight(player, profile, f.height)
	end)
	if not ok then
		fwarn("[RocketIncremental] [Server] 事件处理异常: " .. tostring(err))
		M.NotifyEvent:FireClient(player, { type = "log", msg = "[服务端错误] " .. tostring(err) })
	end
end)
-- 取消登机/离机：恢复角色可见与移动，火箭状态回 Idle；飞行中提前脱离按当前高度结算后收尾传送
M.DeboardEvent.OnServerEvent:Connect(function(player)
	local ok, err = pcall(function()
		local profile = M.getProfile(player)
		if profile.flying then
			-- 2026-12-01（用户拍板）：飞行中取消飞行 → 按当前高度正常结算（金币/经验/埋点），再收尾传送
			local f = profile.flying
			endFlight(player, profile, (f and f.height) or 0)
			return
		end
		if profile.boardedRocket then
			local rocket = profile.boardedRocket
			local st = stateOf(rocket)
			if st and st.state == "Occupied" then
				callScene("setRocketState", rocket, "Idle")
			end
			callScene("setRocketPromptEnabled", rocket, true)   -- 取消登机：恢复交互提示
			profile.boardedRocket = nil
			callScene("setSeatInteractable", rocket, true)   -- v3 修复：取消登机同样恢复模板座椅属性
		end
		callScene("restoreCharacter", player)
		-- v7.8：取消登机 → 信息牌状态回 Lobby
		pcall(function() if M.refreshPlayerInfo then M.refreshPlayerInfo() end end)
	end)
	if not ok then
		fwarn("[RocketIncremental] [Server] 事件处理异常: " .. tostring(err))
		M.NotifyEvent:FireClient(player, { type = "log", msg = "[服务端错误] " .. tostring(err) })
	end
end)
-- v3.1：飞行左右控制——客户端上报按下/抬起（MoveEvent:FireServer(dir, pressed)）
--   dir = -1 左 / 1 右；pressed = true 按下（单击：tapStepDeg 转成角速度脉冲平滑步进；按住：推进循环按 holdSpeedDeg×dt 持续旋转）
--   pressed = false 抬起（清除该方向）；兼容旧 FireServer(dir) 单参（视为按下）
M.MoveEvent.OnServerEvent:Connect(function(player, dir, pressed)
	local ok, err = pcall(function()
		local f = M.getProfile(player).flying
		if not f then return end
		local d = tonumber(dir) or 0
		if d > 0 then d = 1 elseif d < 0 then d = -1 else return end
		f.lastMoveAt = os.clock()   -- v5.7：任意有效方向事件（按下/抬起/心跳）刷新输入时间，供推进循环超时兜底
		local isDown = pressed == nil or pressed == true
		-- v3.4 问题2：起飞保护期——未跨过火箭模型高度前，按下只记录按住标志（供跨过后长按延续），
		--             不步进 tapStepDeg；推进循环内 θ 累加同样被门控 → 起飞初期左右输入整体无效。
		--             f.height 为 km 显示值，需乘 scaleStudsPerKm 转成实际上升 studs 再与阈值比较
		local unlocked = (f.height or 0) * (Config.scaleStudsPerKm or 100) >= (f.inputLockH or Config.inputLockThreshold or 6)
		if isDown then
			if d > 0 and not f.ctrlR then
				f.ctrlR = true
				f.pressT = os.clock()   -- v56：记录按住起始（倾斜按按住时长爬升，单击倾斜小于长按）
				f.ctrl = math.min(1, (f.ctrl or 0) + 1)
				if unlocked then
					-- v6.11：单击不再瞬时跳 f.angle（物理位置跟不上 → 单击无效/跳变），
					--       改为累加 tapDeg 角速度脉冲，推进循环内以 TAP_SPEED_DEG 平滑转完
					f.tapDeg = (f.tapDeg or 0) - Config.tapStepDeg   -- 右钮单击 → θ 减小（视觉右移）
				end
			elseif d < 0 and not f.ctrlL then
				f.ctrlL = true
				f.pressT = os.clock()   -- v56：记录按住起始（倾斜按按住时长爬升，单击倾斜小于长按）
				f.ctrl = math.max(-1, (f.ctrl or 0) - 1)
				if unlocked then
					f.tapDeg = (f.tapDeg or 0) + Config.tapStepDeg   -- 左钮单击 → θ 增大（视觉左移）
				end
			end
		else
			if d > 0 and f.ctrlR then
				f.ctrlR = false
				f.ctrl = math.max(-1, (f.ctrl or 0) - 1)
			elseif d < 0 and f.ctrlL then
				f.ctrlL = false
				f.ctrl = math.min(1, (f.ctrl or 0) + 1)
			end
			if not f.ctrlR and not f.ctrlL then
				f.pressT = nil   -- v56：全部抬起 → 按住时长清零（倾斜目标回 0）
			end
		end
	end)
	if not ok then
		fwarn("[RocketIncremental] [Server] 事件处理异常: " .. tostring(err))
		M.NotifyEvent:FireClient(player, { type = "log", msg = "[服务端错误] " .. tostring(err) })
	end
end)
-- ==================== 注册到跨模块共享总线 ====================
-- v57：调试入口——不依赖客户端 LaunchEvent 也能直接起飞（本地测试/自动化验证用）
M.__startFlightForTest = function(player, coeff) return startFlight(player, tonumber(coeff) or 1.0) end
M.engageRocketPhysics = engageRocketPhysics
M.disengageRocketPhysics = disengageRocketPhysics
-- v6.55d：生成时预构建障碍检测缓存——Server_Terrain 开房生成完成后调用，
-- 一次性量取全部检测盒（约867个）挪到玩家仍在大厅时，首飞零卡顿；
-- 若时序未命中（Flight 尚未加载）返回 false，检测段惰性构建兜底，语义不变。
M.primeObstacleCache = function()
	local folder = workspace:FindFirstChild("GeneratedObstacles")
	if not folder then return false end
	local cache, buckets, obMap = buildObstacleCache()
	if cache then
		obstacleCache = cache
		obstacleBuckets = buckets
		obByInst = obMap
		return true
	end
	return false
end
-- v10.0：逐帧积分用加速度函数——按"当前速度"反推理论加速度（用户拍板：a=a(v)，不用时间；
-- 撞击突变扣速后下一帧按新 v 查加速度，惩罚自然成立）。
-- 推导：加速低速段 v=GATE·(t/t0)^a → a=(a/t0)·GATE^(1/a)·v^(1-1/a)
--       加速高速段（直线）v=GATE+kv·u → a=kv/tauHa（常值）
--       减速高速段（直线）v=vMax−kv·u → a=−kv/tauHd（常值）
--       减速慢飘段 v=GATE·(1−q)^d → a=−(d/tauL)·GATE^(1/d)·v^(1-1/d)
-- 旧两段（quad=false）同理：a_acc=(a/fuelTime)·vMax^(1/a)·v^(1-1/a)；
--                      a_dec=−(d/(fuelTime·coeff))·vFuelEnd^(1/d)·v^(1-1/d)
-- 单位：km/s²（f.v 单位 km/s，dt 秒）。
accelFromV = function(f, vCur)
	-- 2026-11-29 修复：曲线的时间尺度必须用“本局初始燃料时间”(fuelTotalMax)，
	-- f.fuelTime 是截止时刻（吃罐后会变成 t+剩余，越吃越大）。旧实现拿它当持续时间，
	-- 导致吃罐后加速度≈0、减速时间随 t 膨胀（实测 67s 还在慢飘）。
	local baseT = f.fuelTotalMax or f.fuelTime or 3
	if f.phase == "accel" then
		if f.quad and f.quadP then
			local P = f.quadP
			local vEff = math.max(vCur, 1e-6)
			-- 2026-11-13：与 HTML 一致，按当前速度选段；撞击后速度掉到 GATE 以下就走低速律
			if vCur < P.GATE then
				return (P.a / P.t0) * (P.GATE ^ (1 / P.a)) * (vEff ^ (1 - 1 / P.a))
			else
				if not P.tauHa or P.tauHa < 1e-6 then return 0 end
				return P.kv / P.tauHa
			end
		else
			local aExp = (f.mc and f.mc.a) or 2.5
			local vEff = math.max(vCur, 1e-6)
			return (aExp / baseT) * (f.vMax ^ (1 / aExp)) * (vEff ^ (1 - 1 / aExp))
		end
	else
		-- 2026-11-30（用户拍板）：减速曲线延伸到负速度——速度转负后继续沿同一条曲线加速下坠，
		-- 不再在 v=0 夹住。加速度公式用 |v|，方向保持向下。
		-- v=0 时用参考速度 0.01km/s 起算，否则 a=0 → 永远不下坠也不结束（当前这局的卡死根因）。
		local vAbs = math.max(math.abs(vCur or 0), 0.01)
		if f.quad and f.quadP then
			local P = f.quadP
			if vAbs > P.GATE then
				if not P.tauHd or P.tauHd < 1e-6 then return 0 end
				return -P.kv / P.tauHd
			else
				return -(P.d / P.tauL) * (P.GATE ^ (1 / P.d)) * (vAbs ^ (1 - 1 / P.d))
			end
		else
			local dExp = (f.mc and f.mc.d) or 0.8
			local coeff = (f.mc and f.mc.c) or 1.1
			-- 2026-12-01 bug 修复：参考速度取 max(熄火速度, 本局顶速)。
			-- 低速分离后 vFuelEnd≈0 时不会把减速缩成 0；罐子把速度顶到 vMax 以上时也不会因为只用 vMax 而减速过慢。
			local vRef = math.max(f.vFuelEnd or 0, f.vMax or 0)
			return -(dExp / (baseT * coeff)) * (vRef ^ (1 / dExp)) * (vAbs ^ (1 - 1 / dExp))
		end
	end
end
return M