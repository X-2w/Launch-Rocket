local DEBUG_SCENE = false
local _rawPrint, _rawWarn = print, warn
local function sprint(...) if DEBUG_SCENE then _rawPrint(...) end end
local function swarn(...) if DEBUG_SCENE then _rawWarn(...) end end
-- ============================================================
-- launch_rocket_Server_Scene.lua  （Script）  [拆分自 launch_rocket_Core.lua]
-- 功能模块：场景与火箭
--   登机观感（隐藏/恢复角色）/ 火箭状态机 / 登机触发 /
--   玩家进出 / LaunchSite 场景层级（Pad分配/机库/搬运/发射台）/
--   死亡复位 / PlayerAdded-Removing 装配
-- 放置：ServerScriptService（与 Config.lua / Server_Data.lua 同目录）
-- 装配：入口脚本按顺序 require：Config -> Server_Data -> Server_Scene -> Server_Flight
-- 依赖：require Server_Data 获取 M（跨模块共享总线），并把自己的导出符号注册到 M
-- 跨模块共享（全局 + M 注册）：rocketOwners / rocketStates /
--   hideCharacter / restoreCharacter / setRocketPromptEnabled / setRocketState /
--   resetRocketToHome / findSeat / setSeatInteractable / teleportPlayerToDefault /
--   refreshHallRockets / launchPads / launchSiteEnabled /
--   launchPadTopCenter / respawnPos / startLaunchMove / ensurePrompt / findChildCI /
--   templateForRocketId / ensureRocketPrimary / placeRocketOnTop /
--   visualScaleForProfile / scaleRocketVisual / sortedOwnedRocketIds /
--   spawnHallRocketsFor / removeHallRocketsFor / ensureLaunchPadForPlayer /
--   ensureLaunchSiteSpawn / removeLaunchPadsFor / handlePlayerDeath / ensureDeathHandler
-- Flight 模块运行期调用本模块符号（endFlight -> teleportPlayerToDefault/refreshHallRockets；
--   cleanupFlight -> restoreCharacter/resetRocketToHome/setRocketPromptEnabled/setSeatInteractable；
--   DeboardEvent -> resetRocketToHome/setSeatInteractable/restoreCharacter）
-- ============================================================
-- ==================== 模块导出表（跨模块共享总线，与 Server_Data 同源） ====================
local M = require(script.Parent.launch_rocket_Server_Data)   -- 拿到数据模块导出表（RemoteEvent / profiles / getProfile / pushInit / save/load ...）
local Config = require(script.Parent.launch_rocket_Config)
local Analytics = require(script.Parent.launch_rocket_Server_Analytics)
-- 货币单位：>=1000 按 K/M/B 缩写（与客户端 MoneyLabel 同口径）
local function formatMoneyUnit(v, dec)
	v = tonumber(v) or 0
	local neg = v < 0
	local av = math.abs(v)
	local suffix, scaled = "", av
	if av >= 1e9 then suffix, scaled = "B", av / 1e9
	elseif av >= 1e6 then suffix, scaled = "M", av / 1e6
	elseif av >= 1e3 then suffix, scaled = "K", av / 1e3
	end
	local s
	if suffix == "" then
		local d = dec or 0
		s = string.format("%." .. d .. "f", av)
		if d == 0 then s = string.format("%d", math.floor(av + 0.5)) end
	elseif dec then
		s = string.format("%." .. tostring(dec) .. "f", scaled)
	else
		s = (string.format("%.1f", scaled):gsub("%.0$", ""))
	end
	return (neg and "-" or "") .. s .. suffix
end
-- ==================== 日志开关（v-logoff） ====================
-- 默认关闭高频 [RocketDiag] 诊断日志（放置/搬运/instant/传送/PlayerAdded 等调试观察点），
-- 保留 [RocketIncremental] 错误/回退告警。需要重新排查时把 ROCKET_DIAG_LOG 改回 true。
local ROCKET_DIAG_LOG = false
local diagWarn = ROCKET_DIAG_LOG and warn or function() end
-- 跨模块符号统一从 Data 导出表取（兜底全局）：避免依赖全局作用域被遮蔽/Studio 侧文件版本差异导致 nil
local getProfile = M.getProfile or getProfile
local NotifyEvent = M.NotifyEvent or NotifyEvent
local loadProfileFromDataStore = M.loadProfileFromDataStore or loadProfileFromDataStore
local saveProfileToDataStore = M.saveProfileToDataStore or saveProfileToDataStore
local saves = M.saves or saves
local profiles = M.profiles or profiles
local Players = game:GetService("Players")
local ServerStorage = game:GetService("ServerStorage")
local RunService = game:GetService("RunService")   -- 搬运动画逐帧插值（animateMoveToPad）
-- LaunchSite 手动出生：模块装配时全局关闭自动加载角色（Players.CharacterAutoLoads 影响后续加入的玩家，
-- 属性位于 Players 服务而非 StarterPlayer/Player）。玩家加入由 onPlayerAdded 部署完成后手动 LoadCharacter；
-- 死亡由 Died 回调手动重生。
Players.CharacterAutoLoads = false
-- 全局 RemoteEvent 由 Server_Data 创建：LaunchEvent / BuyEvent / MoveEvent / StopEvent / DeboardEvent / NotifyEvent / RocketVisualEvent
-- 全局数据由 Server_Data 提供：profiles / saves / getProfile / checkLevelUp / pushInit / saveProfileToDataStore / loadProfileFromDataStore
-- ==================== 服务端权威状态表（LaunchSite 共用） ====================
-- 火箭归属表：key=火箭实例，value=玩家 UserId（服务端权威，命名不承担归属语义）
rocketOwners = {}
-- 火箭状态表（rocket → 状态描述）
rocketStates = {}
-- Pad 级搬运锁：同一发射台同一时刻只允许一个搬运任务；搬运期间该 Pad 的所有交互都被拒绝
local padMoveLock = {}
-- ==================== 登机观感：隐藏/恢复角色 ====================
local releaseSeatWeld   -- forward：restoreCharacter 恢复前统一清除座椅焊点（实现在后文）
-- 登机成功隐藏玩家角色（透明度+碰撞+冻结移动），离机/飞行结束/死亡/离开时恢复
-- 角色已不存在（重生/离开）时静默跳过，不阻塞调用方
hideCharacter = function(player)
	local char = player.Character
	if not char then return end
	-- ⚠️ 历史致命 Bug（“点火后立刻结束、角色被弹回出生点”的根因）：
	-- 原来把角色所有部件 CanCollide=false → 角色失去地面支撑，登机瞬间开始自由落体，
	-- 几秒后掉出世界 → Humanoid Died → 重生 → teleportPlayerToDefault（日志“飞行结束复位 PadN 重生点”）
	-- → 飞行被中断、火箭归位。现在只做「隐藏 + 冻结」：保留 CanCollide（站得住），并把 HRP 锚定。
	for _, part in ipairs(char:GetDescendants()) do
		if part:IsA("BasePart") then
			part.Transparency = 1
		end
	end
	local hum = char:FindFirstChildOfClass("Humanoid")
	if hum then
		-- 只记录「第一次隐藏前」的速度：重复调用（登机 + 搬运/飞行链路里可能各调一次）
		-- 会把 0 当成原速度存进去，恢复后角色永远走不动或只能一点点挪（表现为"脚一卡一卡"）
		if not hum:GetAttribute("RocketHidden") then
			hum:SetAttribute("RocketPrevWalkSpeed", hum.WalkSpeed)
			hum:SetAttribute("RocketHidden", true)
		end
		hum.WalkSpeed = 0
	end
	-- 锚定 HRP：登机期间角色原地定住（不掉落、不被推走），恢复时解锁
	local hrp0 = char:FindFirstChild("HumanoidRootPart")
	if hrp0 then
		pcall(function()
			if hrp0:GetAttribute("RocketPrevAnchored") == nil then
				hrp0:SetAttribute("RocketPrevAnchored", hrp0.Anchored)
			end
			hrp0.Anchored = true
		end)
	end
end
restoreCharacter = function(player)
	local char = player.Character
	if not char then return end
	releaseSeatWeld(char)   -- v3 修复：恢复可见前清除飞行期间可能产生的座椅焊点，防 HumanoidRootPart 残留在火箭上（"玩家身上小方块"）
	-- v6.18：遍历与属性设置全部 pcall——飞行结束瞬间角色若正处于销毁/重生（部件实例已失效），
	-- 单个部件抛错不再中断收尾链路（此前 restoreCharacter 抛错会跳过 resetRocketToHome 与
	-- teleportPlayerToDefault，表现为火箭悬停高空消失、玩家从高空坠落）
	pcall(function()
		for _, part in ipairs(char:GetDescendants()) do
			if part:IsA("BasePart") and part.Name ~= "HumanoidRootPart" then
				part.Transparency = 0
				part.CanCollide = true
			end
		end
	end)
	-- v3 修复：HumanoidRootPart 官方默认 Transparency=1（不可见）、CanCollide=false，
	-- 恢复时必须保持默认，不能随上面循环改成 0/true，否则角色身上出现可见方块
	local hrp = char:FindFirstChild("HumanoidRootPart")
	if hrp then
		pcall(function()
			hrp.Transparency = 1
			hrp.CanCollide = false
			-- 解除 hideCharacter 期间的锚定
			hrp.Anchored = (hrp:GetAttribute("RocketPrevAnchored") == true)
			hrp:SetAttribute("RocketPrevAnchored", nil)
		end)
	end
	local hum = char:FindFirstChildOfClass("Humanoid")
	if hum then
		pcall(function()
			local prev = hum:GetAttribute("RocketPrevWalkSpeed")
			-- prev 为 0/nil 说明记录异常（旧版本重复隐藏留下的脏数据），回落到默认速度
			hum.WalkSpeed = (prev and prev > 0) and prev or 16
			hum:SetAttribute("RocketHidden", false)
		end)
		pcall(function() hum.Sit = false end)
		pcall(function() hum.PlatformStand = false end)   -- v11：飞行期置 PlatformStand 后统一还原，避免角色永久失去移动控制
		-- v-next：清掉残留的落地/摔倒/坐下状态。飞行期间角色被隐藏+冻结，状态机可能停在
		-- FallingDown / Seated 上，恢复后走路会一顿一顿（跳一下才回到 Running）——这里强制起身。
		pcall(function() hum:ChangeState(Enum.HumanoidStateType.GettingUp) end)
	end
	if hrp then
		pcall(function() hrp.Anchored = false end)   -- 兜底：任何路径锚定过 HRP 都要解掉
	end
end
-- ==================== 火箭状态机 ====================
-- 每枚火箭独立状态：Idle → Occupied → Launching → Resetting → Idle
-- 所有状态转移由服务端管理，客户端只读 Attributes
-- 登机期间禁用交互提示（问题2：登机后 Prompt 仍显示），离机/归位后恢复
setRocketPromptEnabled = function(rocket, enabled)
	if not rocket then return end
	for _, d in ipairs(rocket:GetDescendants()) do
		if d:IsA("ProximityPrompt") then
			d.Enabled = enabled
		end
	end
end
setRocketState = function(rocket, state)
	local st = rocketStates[rocket]
	if not st then return end
	st.state = state
	-- v6.18：SetAttribute 加 pcall——火箭已销毁/离开工作区时不再抛错中断收尾链路
	pcall(function() rocket:SetAttribute("RocketState", state) end)
end
-- 发射结束/离座/死亡/退出后调用：转 Resetting，延迟归位发射台后回 Idle
-- 归位前再次校验状态仍为 Resetting，避免旧异步覆盖新状态（如再次登机）
resetRocketToHome = function(rocket)
	local st = rocketStates[rocket]
	if not st then return end
	setRocketState(rocket, "Resetting")
	task.spawn(function()
		task.wait(0.1)
		local cur = rocketStates[rocket]
		if cur and cur.state == "Resetting" then
			-- v6.18：PivotTo 加 pcall——火箭已销毁/被回收时静默跳过，不中断归位流程
			local okP, errP = pcall(function()
				if rocket.Parent then
					-- v36：先恢复分离出去的模块（挂回火箭 + 原相对位置），否则飞一次少一段
					if M.restoreDetachedStages then M.restoreDetachedStages(rocket) end
					-- v36：完整还原到起飞前的 CFrame（含**朝向**）。旧写法保留当前旋转 →
					-- 飞行中自转过，归位后火箭是斜的，看着就“没还原成原来的”。
					if cur.homeCF then
						-- v38：直接**逐零件搬 CFrame**。实测 `Model:PivotTo()` 对全 Anchored 的模型是 no-op
						-- （delta=0，火箭卡在高空不归位）；逐零件设 CFrame 才真的生效。
						-- 搬完再 PivotTo 一次同步 WorldPivot（no-op 也无害），供后续 GetPivot 用。
						pcall(function() rocket:PivotTo(cur.homeCF) end)
						-- v38 兜底校验：实测部分模型 PivotTo 会 no-op（尤其全 Anchored），
						-- 用包围盒中心比对 homeCF，偏差大就逐零件平移补上。
						-- v57 修复（用户反馈“飞一次之后归位不正常”）：旧实现拿**包围盒中心**与 homeCF.Position
						-- 比对做兜底平移，但 homeCF 记的是 **Pivot**（火箭底部），包围盒中心在箭身中部，
						-- 两者天然差半个箭身；分离段挂回后包围盒更高 → 差值更大 → 每次归位都被强行平移一大截
						-- （沉进发射台 / 悬在空中）。改用 Pivot 自比对：pivot 与 homeCF 不一致才逐零件补平移。
						local okPiv, piv = pcall(function() return rocket:GetPivot() end)
						if okPiv and piv then
							local off = cur.homeCF.Position - piv.Position
							if off.Magnitude > 0.5 then
								for _, d in ipairs(rocket:GetDescendants()) do
									if d:IsA("BasePart") then
										pcall(function() d.CFrame = d.CFrame + off end)
									end
								end
							end
						end
					else
						rocket:PivotTo(CFrame.new(cur.homePos) * (rocket:GetPivot() - rocket:GetPivot().Position))
					end
				end
			end)
			-- v57：归位后清物理速度/角速度（防残留速度让归位后的火箭自己飘走）
			pcall(function()
				if rocket.Parent then
					for _, d in ipairs(rocket:GetDescendants()) do
						if d:IsA("BasePart") then
							d.AssemblyLinearVelocity = Vector3.zero
							d.AssemblyAngularVelocity = Vector3.zero
						end
					end
				end
			end)
			-- v7.5：归位后清飞行广播属性——残留的 RocketHeight/RocketVelH 会让任何残留的
			-- 客户端视觉代理继续外推/校正（防御性兜底，配合代理状态守卫）
			pcall(function()
				if rocket.Parent then
					rocket:SetAttribute("RocketTheta", 0)
					rocket:SetAttribute("RocketHeight", 0)
					rocket:SetAttribute("RocketVelH", 0)
				end
			end)
			setRocketState(rocket, "Idle")
			setRocketPromptEnabled(rocket, true)   -- 归位后恢复交互提示
		end
	end)
end
findSeat = function(rocket)
	if not rocket then return nil end
	local vs = rocket:FindFirstChildOfClass("VehicleSeat")
	if vs then return vs end
	local s = rocket:FindFirstChildOfClass("Seat")
	if s then return s end
	for _, d in ipairs(rocket:GetDescendants()) do
		if d.Name == "Seat" and d:IsA("BasePart") then
			return d
		end
	end
	return nil
end
setSeatInteractable = function(rocket, enabled)
	if not rocket then return end
	local seat = findSeat(rocket)
	if not seat then return end
	pcall(function() if seat:IsA("VehicleSeat") then seat.Disabled = not enabled end end)
	pcall(function()
		if seat:IsA("VehicleSeat") and seat.Occupant then seat.Occupant = nil end
	end)
	pcall(function() seat.Transparency = enabled and 0 or 1 end)
	pcall(function() seat.CanCollide = enabled end)
end
-- 注意：必须赋值给上方 forward 变量（不能写成 local function，否则重新声明导致 restoreCharacter 捕获到 nil）
releaseSeatWeld = function(char)
	if not char then return end
	local hrp = char:FindFirstChild("HumanoidRootPart")
	if not hrp then return end
	for _, j in ipairs(char:GetDescendants()) do
		if j:IsA("Weld") or j:IsA("Snap") or j:IsA("WeldConstraint") then
			local ok, err = pcall(function()
				if (j.Part0 == hrp or j.Part1 == hrp) and j.Parent then
					local other = (j.Part0 == hrp) and j.Part1 or j.Part0
					if other and other:IsA("BasePart") and other.Parent ~= char then
						other.Transparency = 1
						other.CanCollide = false
					end
					j:Destroy()
				end
			end)
			if not ok then swarn("[RocketIncremental] 清除座椅焊点异常: " .. tostring(err)) end
		end
	end
end
-- ==================== 玩家复位（飞行结束/死亡/离开） ====================
-- v3：结算/死亡复位就近重生——优先玩家起飞点（起飞火箭 homePos / 所在区域 Pad）旁边，
-- 不再每次传回默认出生点；无起飞点信息时回退 SpawnLocation/大厅默认位
teleportPlayerToDefault = function(player, rocket)
	local char = player.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart")
	if not hrp then return end
	local hum = char:FindFirstChildOfClass("Humanoid")
	if hum then pcall(function() hum.Sit = false end) end
	if hum then pcall(function() hum.PlatformStand = false end) end   -- v11：复位统一还原 PlatformStand
	if rocket then
		for _, seat in ipairs(rocket:GetDescendants()) do
			if seat:IsA("VehicleSeat") or seat:IsA("Seat") then
				pcall(function()
					if seat:IsA("VehicleSeat") then
						seat.Occupant = nil
						seat.Disabled = true   -- v6.22：传送期间禁捕捉，防引擎下一物理步重捕捉
					else
						seat.Occupant = nil    -- 普通 Seat 无 Occupant 属性，pcall 静默跳过
					end
				end)
			end
		end
		for _, j in ipairs(rocket:GetDescendants()) do
			if j:IsA("Weld") or j:IsA("Snap") or j:IsA("WeldConstraint") then
				pcall(function()
					if (j.Part0 == hrp or j.Part1 == hrp) and j.Parent then
						j:Destroy()
					end
				end)
			end
		end
	end
	releaseSeatWeld(char)
	-- LaunchSite：玩家复位到其 Pad 的重生点（飞行结束/死亡/离开复位统一走这里）
	if launchSiteEnabled() then
		local profile = getProfile(player)
		local idx = profile and profile.launchPad
		local resp = idx and respawnPos(idx)
		if resp then
			-- v6.21 修复：传送前向下 Raycast 验证重生点下方确有实体地面——
			-- 实测 v6.20 日志显示"飞行结束复位 Pad1 重生点"已执行（CFrame 已设置、
			-- 速度已清零），但玩家仍从空中坠落。根因：Respawn_N 标记部件悬空/下方
			-- 无实体地面（或标记在实心发射台内部），传送到 (标记+2) 后角色直接穿透
			-- 下坠，视觉上"根本没传送、从空中掉下去"。故先向下射线确认实体地面：
			-- 命中则取更高点（地面+2）防穿模；未命中回退发射台顶面（LaunchPad 必为
			-- 实体表面），并打印诊断日志供区分场景搭建问题。
			local dest = resp + Vector3.new(0, 2, 0)
			local hitPt = nil
			pcall(function()
				local ray = RaycastParams.new()
				ray.FilterType = Enum.RaycastFilterType.Exclude
				ray.FilterDescendantsInstances = { hrp }
				local h = workspace:Raycast(resp + Vector3.new(0, 12, 0), Vector3.new(0, -40, 0), ray)
				if h then hitPt = h.Position end
			end)
			if hitPt then
				dest = Vector3.new(resp.X, math.max(dest.Y, hitPt.Y + 2), resp.Z)
			else
				local top = nil
				pcall(function() top = launchPadTopCenter(idx) end)
				if top then
					dest = top + Vector3.new(0, 2, 0)
					swarn(string.format("[RocketIncremental] 飞行结束复位 Pad%d：重生点(%s)下方无实体地面，回退发射台顶面 -> %s", idx or -1, tostring(resp), tostring(dest)))
				else
					swarn(string.format("[RocketIncremental] 飞行结束复位 Pad%d：重生点与发射台顶面均不可用，按原坐标传送 %s", idx or -1, tostring(resp)))
				end
			end
			-- v18：避让火箭停放/归位区——火箭归位回发射台时若与重生点重叠，角色与火箭
			-- 部件互相挤压会被物理弹开 → 落地后"一抖一抖/滑动"。检查所有已知火箭的
			-- 停放位置，重生点过近则沿 X/Z 外移（v7.5：避让半径按火箭包围盒半宽+3 计算，
			-- 不再固定 4 studs——放大档位火箭半宽更大，固定值不足仍会重叠推挤）。
			for rk, rs in pairs(rocketStates) do
				if rs and rs.homePos then
					local avoidR = 4
					pcall(function()
						if rk and rk:IsA("Model") then
							local okB, _, szB = rk:GetBoundingBox()
							if okB and szB then avoidR = math.max(szB.X, szB.Z) / 2 + 3 end
						end
					end)
					if (dest - rs.homePos).Magnitude < avoidR then
						local dir = Vector3.new(dest.X - rs.homePos.X, 0, dest.Z - rs.homePos.Z)
						if dir.Magnitude < 0.01 then dir = Vector3.new(1, 0, 0) end
						local npos = rs.homePos + dir.Unit * avoidR
						dest = Vector3.new(npos.X, dest.Y, npos.Z)
						swarn("[RocketIncremental] 传送避让火箭归位区: " .. tostring(player.Name) .. " -> " .. tostring(dest))
						break
					end
				end
			end
			-- 复位朝向：和开局一样面朝圆心，不保留飞行相机/火箭视角
			local face = Vector3.new(-dest.X, 0, -dest.Z)
			if face.Magnitude < 0.01 then face = Vector3.new(0, 0, -1) end
			local spawnCF = CFrame.lookAt(dest, dest + face.Unit)
			hrp.CFrame = spawnCF
			hrp.AssemblyLinearVelocity = Vector3.new()   -- v6.16：清零飞行残留速度，防传送后仍带着上升惯性"跳得特别高"
			-- v18：传送后清全身部件速度（不只 HRP）——火箭起飞时部件被复制瞬移/速度残留，
			-- 复位时 HRP 归零但其它部件仍带速度会继续滑行，视觉"站着不动还在滑动"。
			pcall(function()
				for _, p in ipairs(char:GetDescendants()) do
					if p:IsA("BasePart") then
						p.AssemblyLinearVelocity = Vector3.new()
						p.AssemblyAngularVelocity = Vector3.new()
					end
				end
			end)
			swarn(string.format("[RocketIncremental] 飞行结束复位 Pad%d 重生点: %s -> %s", idx or -1, player.Name, tostring(dest)))
			local function restabilize(delayS, tag, thresh)
				task.delay(delayS, function()
					pcall(function()
						local chk = player.Character
						local cHrp = chk and chk:FindFirstChild("HumanoidRootPart")
						if cHrp then
							local p = cHrp.Position
							local off = p - dest
							-- v18：阈值由调用方指定（首次复位后残留位移 0.1~0.3s 内很小，旧阈值 6
							-- 完全检测不到；延迟检查用 1.2 灵敏捕捉"角色被火箭挤压弹开"的漂移）
							local unstable = math.abs(off.Y) > thresh or math.abs(off.X) > thresh or math.abs(off.Z) > thresh
							if unstable then
								cHrp.CFrame = spawnCF
								cHrp.AssemblyLinearVelocity = Vector3.new()
								pcall(function()
									for _, pp in ipairs(cHrp.Parent:GetDescendants()) do
										if pp:IsA("BasePart") then
											pp.AssemblyLinearVelocity = Vector3.new()
											pp.AssemblyAngularVelocity = Vector3.new()
										end
									end
								end)
							end
						end
					end)
				end)
			end
			-- 只在传送后极短时间内做"被火箭挤开"的纠正（0.3s 内玩家走不了多远，阈值 3 足够灵敏）。
			restabilize(0.1, "0.1s", 3)
			restabilize(0.2, "0.2s", 3)
			restabilize(0.3, "0.3s", 3)
			-- v-next 修复：删掉原来的 restabilize(1.5, "1.5s", 1.2)。
			-- 那个检查在 1.5 秒后拿 1.2 studs 当阈值——玩家正常走路 0.1 秒就超过 1.2，
			-- 于是刚走两步就被拽回复位点、还顺手把全身速度清零，表现就是
			-- 「到处走 → 被传送回去 → 再走脚一卡一卡」。现在 1.5s/3s 只做「掉出世界」救援：
			-- 只有角色掉到发射台顶面以下（穿地/掉出场景）才拉回来。
			local function rescueIfFallen(tag)
				task.delay(tag, function()
					pcall(function()
						local chk = player.Character
						local cHrp = chk and chk:FindFirstChild("HumanoidRootPart")
						local top = launchPadTopCenter(idx)
						if cHrp and top and cHrp.Position.Y < (top.Y - 8) then
							swarn(string.format("[RocketIncremental] 复位救援：%s 掉到台面以下（Y=%.1f），拉回复位点", tostring(player.Name), cHrp.Position.Y))
							cHrp.CFrame = CFrame.new(dest)
							pcall(function()
								for _, pp in ipairs(chk:GetDescendants()) do
									if pp:IsA("BasePart") then
										pp.AssemblyLinearVelocity = Vector3.new()
										pp.AssemblyAngularVelocity = Vector3.new()
									end
								end
							end)
						end
					end)
				end)
			end
			rescueIfFallen(1.5)
			rescueIfFallen(3)
			return
		end
		-- v6.17：Pad 内 Respawn_N 缺失/命名不匹配时回退发射台顶面旁，不再掉出 LaunchSite 分支被库位 homePos 带偏
		if idx then
			local top = launchPadTopCenter(idx)
			hrp.CFrame = CFrame.new(top + Vector3.new(3, 1, 3))
			hrp.AssemblyLinearVelocity = Vector3.new()
			swarn("[RocketIncremental] 飞行结束复位（Respawn 缺失回退发射台旁）: " .. tostring(player.Name) .. " -> " .. tostring(top))
			return
		end
	end
	local pos
	local ref
	if rocket and rocketStates[rocket] and rocketStates[rocket].homePos then
		ref = rocketStates[rocket].homePos   -- 起飞点：火箭发射台位置
	end
	if ref then
		-- 起飞点旁 3 格（水平偏移，Y 抬到 pad 顶面上方，防与归位火箭重叠）
		pos = ref + Vector3.new(3, 1, 3)
	else
		local spawn = workspace:FindFirstChildOfClass("SpawnLocation")
		if spawn then
			pos = spawn.Position
		else
			pos = Vector3.new(0, 3, 0)
		end
	end
	hrp.CFrame = CFrame.new(pos + Vector3.new(0, 2, 0))
	hrp.AssemblyLinearVelocity = Vector3.new()   -- v6.16：清零飞行残留速度，防传送后仍带着上升惯性"跳得特别高"
	swarn("[RocketIncremental] 飞行结束复位（兜底）: " .. tostring(player.Name) .. " -> " .. tostring(pos))
end
-- ==================== 登机触发（服务端监听 → 转发客户端） ====================
-- LocalScript 无法监听 ClickDetector，须由服务端监听 Rocket 的交互后转发，
-- 客户端收到 boarding 通知再切 boarding 界面。
task.spawn(function()
	-- 为场景内所有火箭的交互控件绑定登机触发（不依赖固定名 Rocket，多火箭各乘各的）
	-- 归属机制：火箭模型/单 Part 内可放名为 Owner 的 StringValue（Value=玩家名），无 Owner 视为公共火箭
	local function findRocketOf(inst)
		-- 确定交互所属的火箭实例：必须取最外层 Model（整枚火箭）。
		-- v28.9 修复：交互 Prompt 可能手动挂在 Stage 子 Model 内部（如 Stage2.Union），
		-- FindFirstAncestorOfClass 只返回"最近"的 Model 祖先 → 误把 Stage2 当火箭，
		-- 导致飞行只焊 Stage2 内部零件、其余 Stage 原地不动。沿父级链回溯到最外层 Model。
		-- v29 修复（致命）：Workspace 继承自 Model，workspace:IsA("Model") 为 true，
		-- 旧写法 `while rocket.Parent:IsA("Model") do rocket = rocket.Parent end` 会一路爬到
		-- Workspace 本身 → profile.boardedRocket = Workspace → 飞行时把整张地图当火箭：
		-- engage 把 workspace 下 16000+ 零件全部解锁焊接、pvDrive 变成 workspace.CameraAnchor，
		-- 真正的火箭纹丝不动（实测 [RocketDiag][end] rocket=Workspace / pv=Workspace.CameraAnchor）。
		-- 现在按命名精确回溯，并显式排除 Workspace / DataModel。
		local rocket = nil
		local node = inst
		while node and node ~= workspace and node ~= game do
			if node:IsA("Model") and not node:IsA("Workspace")
				and (node.Name:match("^LaunchRocket_") or node.Name:match("^BgRocket_") or node.Name:match("^HangarRocket_")) then
				rocket = node
			end
			node = node.Parent
		end
		if not rocket then
			-- 兜底（火箭未按规范命名）：最近 Model 往上回溯最多 4 层，跳过 Workspace / 场景容器
			local depth = 0
			node = inst
			while node and node ~= workspace and node ~= game and depth < 4 do
				if node:IsA("Model") and not node:IsA("Workspace")
					and not (node.Name:match("^Pad_%d+$") or node.Name:match("^Deck_%d+$")
						or node.Name:match("^AirWall_%d+$") or node.Name == "Bridge" or node.Name == "LaunchSite" or node.Name == "Teleport" or node.Name:match("^Teleport")) then
					rocket = node
				end
				node = node.Parent
				depth = depth + 1
			end
		end
		-- 兜底：无 Model 祖先时退回父级 BasePart 或控件本身（单零件火箭/展平场景）
		if not rocket then
			if inst.Parent and inst.Parent:IsA("BasePart") then
				rocket = inst.Parent
			else
				rocket = inst
			end
		end
		return rocket
	end
	local function onBoarding(player, inst)
		-- v3 修复：登机链路整体容错，FireClient(boarding) 之前任何一步抛错也回显到玩家控制台
		local okB, errB = pcall(function()
			local profile = getProfile(player)
			local rocket = findRocketOf(inst)
			-- 服务端独立校验登舱请求（不依赖客户端 Prompt 显隐，客户端无法伪造绕过）
			-- 1) 玩家有效、火箭存在（inst 由服务端 Triggered 回调给出，player 必然在线）
			if not rocket or not rocket.Parent then
				return
			end
			-- 2) 归属校验：服务端归属表 rocketOwners 优先，回退火箭 OwnerId 属性；
			--    两者都没有 → 视为公共火箭放行；有归属且与触发玩家 UserId 不符则拒绝
			local ownerId = rocketOwners[rocket]
			if ownerId == nil then
				ownerId = rocket:GetAttribute("OwnerId")
			end
			if ownerId ~= nil and ownerId ~= player.UserId then
				NotifyEvent:FireClient(player, { type = "board_fail", reason = "这不是你的火箭" })
				return
			end
			-- 3) 状态允许登舱：大厅火箭需 Idle；手动放置无状态者跳过（兼容旧场景）
			local st = rocketStates[rocket]
			if st and st.state ~= "Idle" then
				NotifyEvent:FireClient(player, { type = "board_fail", reason = "火箭当前不可用" })
				return
			end
			-- 3.5) 背景火箭拒绝：LaunchSite 无玩家 Pad 的锚固装饰，任何玩家不可交互不可用
			if st and st.background then
				NotifyEvent:FireClient(player, { type = "board_fail", reason = "背景火箭不可交互" })
				return
			end
			-- 4) Seat 未占用（模板含 Seat/VehicleSeat 时校验；无 Seat 模板跳过）
			local seat = st and findSeat(rocket)
			if seat and seat.Occupant ~= nil then
				NotifyEvent:FireClient(player, { type = "board_fail", reason = "座位已被占用" })
				return
			end
			-- 5) 玩家未驾驶其他火箭（防同时多乘）
			if profile.flying then
				NotifyEvent:FireClient(player, { type = "board_fail", reason = "你正在飞行中" })
				return
			end
			local cur = profile.boardedRocket
			if cur and cur ~= rocket and rocketStates[cur] and rocketStates[cur].state ~= "Idle" then
				NotifyEvent:FireClient(player, { type = "board_fail", reason = "你已在其他火箭上" })
				return
			end
			-- ===== LaunchSite：机库交互 → 搬运到发射台（火箭尚在库位/道路时） =====
			-- 火箭若已在发射台（水平距离 < padLockRadius）则跳过，继续下方正常登机流程
			if launchSiteEnabled() then
				local stR = rocketStates[rocket]
				local padIdx = stR and stR.padIdx
				if padIdx and padModel(padIdx) then
					-- v72（关键）：用权威状态 stR.onPad 判断是否已在发射台，不再靠位置猜。
					-- 旧的位置判断在搬运/归位坐标有微小偏差时会把“已在发射台”误判成“还在机库”，
					-- 结果点发射台火箭却触发搬运并 return → 不登机 → 相机跟随不启动。
					-- v73：该 Pad 正在搬运时拒绝一切交互（移动期间点其他火箭无效）
					if padMoveLock[padIdx] then
						NotifyEvent:FireClient(player, { type = "board_fail", reason = "发射台正在搬运中，请稍候" })
						return
					end
					-- v72（关键）：用权威状态 stR.onPad 判断是否已在发射台，不再靠位置猜
					local atPad = stR and stR.onPad
					if not atPad then
						local okMove, reason = startLaunchMove(player, padIdx, rocket)
						if okMove then
							NotifyEvent:FireClient(player, { type = "log", msg = string.format("Moving rocket to launch pad (%.1f s).", Config.launchSite.moveDuration) })
						else
							NotifyEvent:FireClient(player, { type = "board_fail", reason = reason or "火箭搬运失败" })
							swarn("[RocketIncremental][LaunchSite] 机库搬运被拒：" .. tostring(player.Name) .. " 原因=" .. tostring(reason))
						end
						return
					end
				end
			end
			-- 通过：置 Occupied、隐藏玩家角色并转发客户端切 boarding 界面（附带 rocket 供相机跟随）
			if st then setRocketState(rocket, "Occupied") end
			profile.boardedRocket = rocket
			Analytics.logOnboardingStep(player, 2, "Boarded Rocket")
			hideCharacter(player)
			-- v3 防残留清理保留：释放历史座椅焊点 + 隐藏模板座椅装饰部件（无则无操作）。
			releaseSeatWeld(player.Character)   -- v3 修复：清除座椅残留焊点，防 HumanoidRootPart 被拖离身体形成"小方块"
			setSeatInteractable(rocket, false)   -- v3 修复：隐藏模板座椅部件（无座椅模板时 findSeat 返回 nil，无操作）
			setRocketPromptEnabled(rocket, false)   -- 问题2：登机后禁用交互提示（离机/归位时恢复）
			-- v7.4：随登机通知下发相机缩放配置（Config.cameraZoom 四值）——客户端不直接读
			-- ServerScriptService（内容不复制到客户端，require 会无限挂起），改由服务端随事件下发
			NotifyEvent:FireClient(player, { type = "boarding", rocket = rocket, zoom = Config.cameraZoom })
			NotifyEvent:FireClient(player, { type = "log", msg = "Boarded " .. rocket.Name .. "." })
			-- v7.8：登机成功 → 信息牌状态刷新为 Boarding
			pcall(function() if M.refreshPlayerInfo then M.refreshPlayerInfo() end end)
		end)   -- pcall 结束
		if not okB then
			swarn("[RocketIncremental] 登机处理异常: " .. tostring(errB))
			NotifyEvent:FireClient(player, { type = "log", msg = "Boarding error: " .. tostring(errB) })
		end
	end
	-- 统一绑定入口：既有实例 + 动态新实例都走这里。
	-- ⚠️ 不能用 MarvisBound 属性做去重：属性会随 place 保存 / Play 快照持久化，
	-- 一旦某次运行写入过，之后每次 Play 都会认为“已绑定”直接 return → Prompt 永远不绑
	-- Triggered → 玩家点登机毫无反应（实测 LaunchRocket_6_1 的 Prompt 带 MarvisBound=true，登机完全失效）。
	-- 改用运行时弱键表：每次脚本执行都是新表，实例销毁自动回收。
	local boundInteract = setmetatable({}, { __mode = "k" })
	-- 世界传送门（workspace.Teleport 里的 ProximityPrompt，如 "Space Station"）不归登机系统管，
	-- 否则按下传送按钮会直接走 onBoarding → 误进登机状态。它由 launch_rocket_WorldPortal 绑定。
	local function isPortalInteract(inst)
		if inst.Name == (Config.portalPromptName or "Space Station") then return true end
		local tp = workspace:FindFirstChild("Teleport", true)
		return tp ~= nil and inst:IsDescendantOf(tp)
	end
	local function bindInteract(inst)
		if boundInteract[inst] then
			return
		end
		if isPortalInteract(inst) then
			boundInteract[inst] = true
			return
		end
		boundInteract[inst] = true
		pcall(function() inst:SetAttribute("MarvisBound", nil) end)   -- 清掉历史残留属性
		-- 运行时兜底修复（服务端改属性会同步到客户端），对动态新实例同样生效
		-- v4：Prompt 由用户手动放置，脚本不再覆盖用户的 ActionText/Enabled/激活距离/视线遮挡设置
		if inst:IsA("ProximityPrompt") then
			-- 仅做父级兜底：Prompt 父级必须是 BasePart 才会显示交互提示；挂在 Model 上时重挂到所属模型内第一个 BasePart
			if not inst.Parent or not inst.Parent:IsA("BasePart") then
				local model = inst:FindFirstAncestorOfClass("Model")
				if model then
					local basePart
					for _, child in ipairs(model:GetDescendants()) do
						if child:IsA("BasePart") then
							basePart = child
							break
						end
					end
					if basePart then
						inst.Parent = basePart
					end
				end
			end
			-- 仅绑定登机事件，其余属性由用户手动设置
			inst.Triggered:Connect(function(player)
				onBoarding(player, inst)
			end)
		elseif inst:IsA("ClickDetector") then
			inst.MouseClick:Connect(function(player)
				onBoarding(player, inst)
			end)
		end
		-- （不再写 MarvisBound 属性：会持久化到 place 里，导致下次 Play 跳过绑定）
	end
	-- 既有实例：一次性遍历绑定
	for _, inst in ipairs(workspace:GetDescendants()) do
		if inst:IsA("ProximityPrompt") or inst:IsA("ClickDetector") then
			bindInteract(inst)
		end
	end
	-- 动态新实例：监听 DescendantAdded 增量绑定
	workspace.DescendantAdded:Connect(function(inst)
		if inst:IsA("ProximityPrompt") or inst:IsA("ClickDetector") then
			bindInteract(inst)
		end
	end)
	-- AUTO 自动登机：客户端走到火箭旁后主动请求登机（复用 onBoarding 全部校验；inst 传火箭 Model）
	local AutoBoardEvent = M.AutoBoardEvent or AutoBoardEvent
	if AutoBoardEvent then
		AutoBoardEvent.OnServerEvent:Connect(function(plr, rocket)
			if not plr or not rocket or not rocket:IsA("Model") then return end
			onBoarding(plr, rocket)
		end)
	end
end)
-- ==================== 玩家进出与交互绑定系统 ====================
-- 职责：玩家进出事件绑定与交互提示（ProximityPrompt/ClickDetector）、离开保存内存存档（不删永久数据）；
--       登舱权限与状态机见 onBoarding / 火箭状态机区段
-- v4：ProximityPrompt 由用户手动放置在火箭模板上，脚本不再自动创建/覆盖属性
ensurePrompt = function(rocket)
	if not rocket then return nil end
	for _, d in ipairs(rocket:GetDescendants()) do
		if d:IsA("ProximityPrompt") then
			return d
		end
	end
	return nil
end
-- 机库火箭的购买提示（价格写在 ObjectText）：只对机库火箭创建，发射台上的不创建
local function ensureBuyPrompt(rocket)
	local typeId = tonumber(rocket:GetAttribute("RocketId"))
	local price = tonumber(rocket:GetAttribute("RocketTypePrice"))
	if not typeId or not price or price <= 0 then return end
	-- 挂在最低的零件上，玩家站在底座旁就能触发（大火箭几何中心太高）
	local part = nil
	for _, d in ipairs(rocket:GetDescendants()) do
		if d:IsA("BasePart") and (not part or d.Position.Y < part.Position.Y) then
			part = d
		end
	end
	if not part then return end
	if part:FindFirstChild("BuyRocketPrompt") then return end
	local p = Instance.new("ProximityPrompt")
	p.Name = "BuyRocketPrompt"
	p.ActionText = "Buy"
	local typeName = tostring(rocket:GetAttribute("RocketTypeName") or typeId)
	-- 2026-11-30：购买提示里带上型号推力（N），方便和当前发射台火箭对比
	local firstTier = Config.typeTiers and Config.typeTiers[typeId] and Config.typeTiers[typeId][1]
	local thrustN = firstTier and Config.rocketThrust and Config.rocketThrust[firstTier]
	local thrustStr = thrustN and ("  " .. formatMoneyUnit(thrustN * 1e6, 2) .. "N") or ""
	p.ObjectText = string.format("%s%s  $%s", typeName, thrustStr, formatMoneyUnit(price, 2))
	p.MaxActivationDistance = 16
	p.RequiresLineOfSight = false
	p.HoldDuration = 0.2
	p.Parent = part
	p.Triggered:Connect(function(player)
		if M.buyRocketType then M.buyRocketType(player, typeId) end
	end)
end
-- 子级查找：先精确匹配，未命中再大小写不敏感兜底（场景命名可能为 launchhall/area_1/pad_1）
findChildCI = function(parent, name)
	if not parent then return nil end
	local hit = parent:FindFirstChild(name)
	if hit then return hit end
	local low = string.lower(name)
	for _, c in ipairs(parent:GetChildren()) do
		if string.lower(c.Name) == low then return c end
	end
	return nil
end
-- v3：名牌逻辑已删除（火箭不带名牌、不显示所有者昵称/等级等标识；归属仅用于服务端权限校验）
-- v8 模板选择（双模式）：
-- 默认（玩家火箭）：一律取 RocketTemplate_1——玩家机库/发射台/背景所有玩家火箭展示统一 1 号模型，
--   不随拥有/装备型号变化（商店升级火箭、升级燃料都不改变模型）；仅当 1 号也不存在才回退通用模板。
-- forceExact=true（背景装饰）：精确取 RocketTemplate_<id>（背景 Pad 按 1/2/3/4 各摆 1 个专属模型），
--   模板不存在返回 nil，由调用方跳过该槽位（不报错不中断）。
-- v9 模板命名切换（对应商店 1~4 号）：Rocket1_STS / Rocket2_SLS / Rocket3_Starship / Rocket4_Saturn
-- v75：型号→模型映射改为读 Config.rocketTemplates（按世界不同），Config 未配时用内置兼容值
local TEMPLATE_NAMES = Config.rocketTemplates or {
    [1] = "Rocket1_STS",
    [2] = "Rocket2_SLS",
    [3] = "Rocket3_Starship",
    [4] = "Rocket4_Saturn",
}
templateForRocketId = function(id, forceExact)
    local name = TEMPLATE_NAMES[id]
    -- v67：5+ 型号没有专属模型，玩家火箭统一用最后一套（土星五号）代表高世界
    if not name and id and id > 4 then name = TEMPLATE_NAMES[4] end
    if forceExact then
        if not name then return nil end
        return ServerStorage:FindFirstChild(name)
    end
    -- 玩家火箭展示统一 1 号（STS）；1 号缺失时回退到该 id 专属模板，再兜底 nil（不生成）
    -- v67 测试开关：unlockAllRockets 时玩家火箭也按型号取模板（1=STS/2=SLS/3=Starship/4=Saturn，5+ 回退 1 号）
    if Config.test and Config.test.unlockAllRockets then
    	local exact = name and ServerStorage:FindFirstChild(name)
    	if exact then return exact end
    end
    local placeholder = ServerStorage:FindFirstChild("Rocket1_STS")
    if placeholder then return placeholder end
    return name and ServerStorage:FindFirstChild(name)
end
-- v6：火箭 Pivot（PrimaryPart）相对自身 AABB 中心的 Y 偏移。
-- PivotTo 消费的是 Pivot 点：若 PrimaryPart 不在模型几何中心（模板常用引擎/驾驶舱作 PrimaryPart），
-- 直接"顶面 + halfH"会把 AABB 下沿抬到 top.Y + offsetY，整体悬空。
-- 补偿后 AABB 下沿恰好贴顶面：Pivot 目标 Y = top.Y + halfH + offsetY。
-- 单 Part 模板 Pivot=Part 中心=AABB 中心，偏移恒为 0。
local function rocketPivotOffsetY(rocket)
	if not rocket or rocket:IsA("BasePart") then return 0 end
	local ok, center = pcall(function() return rocket:GetBoundingBox() end)
	if ok and center and center.Y then
		return rocket:GetPivot().Position.Y - center.Y
	end
	return 0
end
-- v23：PrimaryPart 几何中心锚点方案（不再赌模板属性）。
-- 根因（实测定案）：模板实际没有 PrimaryPart——用户手动复制模板视角正常，
-- 是官方相机对无 PrimaryPart 的 Model subject 自动 fallback 到整体包围盒中心；
-- 部署流程原先把 PrimaryPart 设为 Enter Rocket 挂载父级（底部部件），
-- 官方相机围绕底部 → 相机贴地。v22"信任模板自带轴"是错误推断（模板根本无轴），无效。
-- 方案：部署时在火箭几何中心（GetBoundingBox 中心）显式创建 1×1×1 透明锚点
-- ==================== 优化项 5：模板级 AABB 测量缓存 ====================
-- 机库/背景/instant 部署路径以模板 Name 为 key 缓存 AABB 测量结果
--（offY=底部贴顶面偏移、dx/dz=放置水平补偿、centerOffset=AABB中心相对Pivot偏移），
-- 同模板多枚克隆体仅首枚实测，后续复用，消除重复 GetBoundingBox。
-- 仅"未缩放"部署路径使用；外部调用不传 cacheKey，走原实测逻辑。
local aabbCache = {}
-- ==================== v60：世界轴对齐包围盒（AABB）====================
-- ⚠️ Model:GetBoundingBox() 返回的是**有向**包围盒（OBB），size 是模型自身旋转轴上的分量。
-- 新模板 Rocket1~4 内部零件带旋转残留（Pivot 旋转不为 0），OBB 的 Y 根本不是世界高度
-- （实测 Rocket2_SLS：OBB.Y=6.17，真实世界高 51.05）→ 用它算 offY / 贴地校验会悬空或穿模。
-- 这里逐零件 8 角点求世界 min/max，得到真正的世界 AABB。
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
-- 作为 PrimaryPart。之后 GetPivot/PivotTo 基准恒为几何中心，官方相机围绕几何中心，
-- 与"用户复制体正常视角"同源；缩放/摆位后每次调用重新对准 AABB 中心，幂等。
ensureRocketPrimary = function(rocket, cacheKey)
	if not rocket or not rocket:IsA("Model") then return end
	local anchor = rocket:FindFirstChild("CameraAnchor")
	if not anchor or not anchor:IsA("BasePart") then
		anchor = Instance.new("Part")
		anchor.Name = "CameraAnchor"
		anchor.Size = Vector3.new(1, 1, 1)
		anchor.Transparency = 1
		anchor.CanCollide = false
		anchor.CanQuery = false
		anchor.CanTouch = false
		anchor.Anchored = true
		anchor.Locked = true
		-- v7.2：创建后先不挂进 Model（测量后放入），避免 GetBoundingBox 把(0,0,0)锚点算进包围盒
	end
	-- v7.2：测量前把锚点移出 Model——GetBoundingBox 会把锚点自身算进包围盒，
	-- 新建锚点默认在(0,0,0)会拉偏"AABB中心"，导致 PrimaryPart（Studio 移动轴/相机围绕点）不在真实几何中心。
	-- 每次调用把锚点对准真实 AABB 中心（克隆后/缩放后/摆位后均正确；中心随缩放平移，锚点即基准）
	-- v63（关键）：记住当前 Pivot 的**旋转**，下面设 anchor 时必须保留它。
	-- 旧版一律 `CFrame.new(aabbC)`（旋转归单位）→ 第二次 PivotTo 又转一遍 rot，
	-- 模型实际转了 2×rot（实测大量火箭差 90°/180°）。
	local _okPv, _pv = pcall(function() return rocket:GetPivot() end)
	local curRot = (_okPv and _pv) and _pv.Rotation or CFrame.new()
	local wasParent = anchor.Parent
	if wasParent then anchor.Parent = nil end
	-- 优化项 5：模板级 AABB 中心偏移缓存（key=模板 Name）——同模板克隆体锚点复用首枚测量结果
	-- v60：锚点恒对准**当前世界 AABB 中心**。
	-- ⚠️ 旧实现有缓存分支 `anchor.CFrame = GetPivot().Position + cached.centerOffset`，
	-- 而 GetPivot 上一轮已经被设成 AABB 中心 → 每次调用再加一遍偏移，锚点越飘越远。
	-- 旧模板 Pivot 就在中心（centerOffset≈0）所以没暴露；新模板 Rocket1~4 偏移几十 studs，
	-- 表现就是机库/发射台“悬空 16 studs / 沉地 30 studs”。
	local aabbC, aabbS = worldAABB(rocket, "CameraAnchor")
	anchor.CFrame = CFrame.new(aabbC) * curRot   -- v63：保留旋转，避免第二次 PivotTo 重复旋转
	pcall(function() anchor.Size = Vector3.new(1, 1, 1) end)
	anchor.Parent = rocket
	rocket.PrimaryPart = anchor
	-- v60：Pivot 固定在**几何中心**（CameraAnchor），不再尝试 PivotOffset。
	-- 说明：Model 没有 PivotOffset 属性（只有 BasePart 有），赋值会抛错；
	-- 且 Flight 的结构自愈会把 PrimaryPart 强制设回 CameraAnchor。
	-- 所以 Pivot 恒在几何中心，贴地由 rocketBottomOffsetY 实测「AABB 下沿相对 Pivot 偏移」补偿。
end
-- 必须在调用前保证 rocket 已 PivotTo 到任意已知位置（放置后再量）：
-- 未放置的克隆模型 GetBoundingBox 受装配/锚定状态影响测量不可靠，直接"顶面+半高+中心偏移"
-- 会整体悬空（上轮 rocketPivotOffsetY 即因此未根治）。单 Part 模板 Pivot=中心，偏移=Size.Y/2。
local function rocketBottomOffsetY(rocket, cacheKey)
	if not rocket then return 0 end
	if rocket:IsA("BasePart") then return rocket.Size.Y / 2 end
	if rocket:IsA("Model") then
		ensureRocketPrimary(rocket, cacheKey)
	end
	-- 优化项 5：模板级 offY 缓存命中直接复用（首枚实测后写入）
	local cached = cacheKey and aabbCache[cacheKey]
	if cached and cached.offY ~= nil then
		return cached.offY
	end
	-- v60：用**世界 AABB** 测底沿（OBB 的 sz.Y 不是世界高度，Rocket2 会差 8 倍）
	local center, sz = worldAABB(rocket, "CameraAnchor")
	if sz and sz.Y and sz.Y > 0 then
		local offY = rocket:GetPivot().Position.Y - (center.Y - sz.Y / 2)
		if cacheKey then
			local cc = aabbCache[cacheKey] or {}
			cc.offY = offY
			aabbCache[cacheKey] = cc
		end
		return offY
	end
	return 0
end
-- v7：三步稳定放置（先 PivotTo 临时位 → 实测 AABB 下沿偏移 → 重算再 PivotTo）：
-- 1) Pivot 先落在顶面 top.Y；2) rocketBottomOffsetY 实测「Pivot 相对 AABB 下沿偏移」；
-- 3) Pivot 目标 Y = top.Y + offset → AABB 下沿恰好贴顶面。
-- 返回 offset，供 homePos / 搬运路径复用同一基准。
-- v6.44：水平/垂直都以模板自带 Pivot 为基准（用户模板 Model 轴在几何中心）：
-- 不再找 "Enter Rocket" 部件做二次修正——直接用 Pivot 对齐 top 中心；
-- 垂直方向仍按 AABB 下沿贴地（物理正确，由 rocketBottomOffsetY 实测补偿）。
-- v6.43 诊断：放置前/后各打一行关键坐标（top 目标、PrimaryPart、模板旋转、最终水平偏差），
-- 跑一次看日志即可判定：是"目标中心找错"还是"模板轴不在几何中心"还是"模板自带旋转歪"
-- v60（用户要求）：放置时模型局部 **-X 朝向圆心**（LaunchSite 中心 = 世界原点）。
-- 推导：lookAt 让局部 -Z 指向圆心；再绕 Y 转 -90°，局部 -X 落到 -Z 的位置，被 lookAt 带走。
local function facingCenterRot(pos)
	local flat = Vector3.new(pos.X, 0, pos.Z)
	if flat.Magnitude < 1e-3 then
		return CFrame.new()
	end
	return CFrame.lookAt(Vector3.zero, -flat.Unit) * CFrame.Angles(0, -math.pi / 2, 0)
end
-- v60（关键）：克隆体的 Pivot 旋转可能残留——Rocket2_SLS 是 (0,-180,-90)、Rocket3 是 (0,90,0)。
-- PivotTo 按「零件相对 Pivot」整体变换，目标只带 Y 轴旋转，残留的 90° 会把整个模型**转躺**
-- （实测 Rocket2 放置后高度从 51 变 6.4，像被拍扁在地上，底部直接沉到 -21）。
-- 放置前先把 Pivot 旋转归零（**位置不动**，offY 补偿逻辑照常工作）。
local function resetPivotRotation(rocket)
	if not rocket or not rocket:IsA("Model") then return end
	local ok, pv = pcall(function() return rocket:GetPivot() end)
	if not ok or not pv then return end
	-- PrimaryPart 存在时 WorldPivot 不生效，先清掉（后续 ensureRocketPrimary 会重设）
	if rocket.PrimaryPart then pcall(function() rocket.PrimaryPart = nil end) end
	pcall(function()
		rocket.WorldPivot = CFrame.new(pv.Position)
	end)
end

placeRocketOnTop = function(rocket, top, rot, cacheKey)
	resetPivotRotation(rocket)   -- v60：先把 Pivot 旋转归零，否则 PivotTo 会把模型转躺
	-- v61（用户拍板）：克隆体自带的粒子默认 Enabled=true / Rate 很高，
	-- 升级重建 / 新部署的瞬间会喷一下火焰和气流（客户端 mute 循环有间隙，堵不住）。
	-- 服务端在放置前就把它们关掉并记下原值：复制到客户端时天然是关的，
	-- 客户端 FX 的 capture 也能通过 FX_OrigRate 拿回真实原值。
	do
		for _, d in ipairs(rocket:GetDescendants()) do
			if d:IsA("ParticleEmitter") then
				if d:GetAttribute("FX_OrigRate") == nil then
					d:SetAttribute("FX_OrigRate", d.Rate)
				end
				d.Rate = 0
				d.Enabled = false
			end
		end
	end
	rot = rot or facingCenterRot(top)   -- 默认让模型 -X 朝向圆心
	local cachedGeo = cacheKey and aabbCache[cacheKey]
	if cachedGeo and cachedGeo.offY ~= nil then
	-- v60：缓存分支必须先把 Pivot 统一到 AABB 中心！
	-- 新克隆体的 Pivot 还是模板自带位置（Rocket1/3 在底部、Rocket2 在中部、Rocket4 在顶部），
	-- 而 cachedGeo.offY 是按「Pivot=几何中心」实测的（=半高），直接套上去会整体偏一个半高
	-- （实测：Pad_1 首枚正确，后续 Pad 悬空 16 / 沉地 30）。
		ensureRocketPrimary(rocket, cacheKey)
		rocket:PivotTo(CFrame.new(top.X, top.Y, top.Z) * rot)
		local off = cachedGeo.offY
		rocket:PivotTo(CFrame.new(top.X, top.Y + off, top.Z) * rot)
		if (math.abs(cachedGeo.dx or 0) > 0.001) or (math.abs(cachedGeo.dz or 0) > 0.001) then
			local pivot = rocket:GetPivot()
			rocket:PivotTo(pivot * CFrame.new(-(cachedGeo.dx or 0), 0, -(cachedGeo.dz or 0)))
		end
		ensureRocketPrimary(rocket, cacheKey)
		diagWarn(string.format("[RocketDiag] %s 放置完成（AABB缓存命中 template=%s）| Pivot=%.2f,%.2f,%.2f | 目标=%.2f,%.2f,%.2f",
			rocket.Name, cacheKey, rocket:GetPivot().Position.X, rocket:GetPivot().Position.Y, rocket:GetPivot().Position.Z, top.X, top.Y, top.Z))
		do
			local _, pyaw, _ = rot:ToOrientation()
			rocket:SetAttribute("PlaceYaw", pyaw)   -- v61：飞行自转基准读它
			rocket:SetAttribute("PlaceRot", rot)     -- v75：重建/升级时复用同一个摆放旋转
		end
		return off
	end
	local ry, rx, rz = rot:ToEulerAnglesYXZ()
	diagWarn(string.format("[RocketDiag] %s 放置前 | 目标top=%.2f,%.2f,%.2f | Primary=%s | 模板旋转X=%.2f Y=%.2f Z=%.2f",
		rocket.Name, top.X, top.Y, top.Z,
		rocket.PrimaryPart and rocket.PrimaryPart.Name or "NONE",
		math.deg(rx or 0), math.deg(ry or 0), math.deg(rz or 0)))
	rocket:PivotTo(CFrame.new(top.X, top.Y, top.Z) * rot)
	local off = rocketBottomOffsetY(rocket, cacheKey)
	-- v7.1：垂直=底部贴顶面（rocketBottomOffsetY 实测）；水平=AABB 中心对齐 top（而非 Pivot 对齐），
	-- 保证相机基准（PrimaryPart=几何中心锚点）与目视中心都在发射台正中心
	rocket:PivotTo(CFrame.new(top.X, top.Y + off, top.Z) * rot)
	-- v7.1 追加：放置后再量一次最终 AABB 中心，若水平偏离 top 则整体平移补偿（补偿缩放/装配测量误差），
	-- 并最终把 PrimaryPart 锚点强制对准最终 AABB 中心——相机围绕点=发射台中心，杜绝"歪/贴地"。
	local anchorKeep = rocket:FindFirstChild("CameraAnchor")
	if anchorKeep then anchorKeep.Parent = nil end
	-- v60：全部改用**世界 AABB**（OBB 的 size.Y 不是世界高度，会误判悬空/穿模）
	local bbC, bbS = worldAABB(rocket, "CameraAnchor")
	if bbS then
		local dx = bbC.X - top.X
		local dz = bbC.Z - top.Z
		local dy = (bbC.Y - bbS.Y / 2) - top.Y   -- 底部贴顶面校验
		if math.abs(dx) > 0.001 or math.abs(dz) > 0.001 then
			local pivot = rocket:GetPivot()
			rocket:PivotTo(pivot * CFrame.new(-dx, 0, -dz))
		end
		local p2 = rocket:GetPivot().Position
		local bb2, sz2 = worldAABB(rocket, "CameraAnchor")
		diagWarn(string.format("[RocketDiag] %s 放置后 | Pivot=%.2f,%.2f,%.2f | AABB中心=%.2f,%.2f,%.2f | 目标=%.2f,%.2f,%.2f | 水平偏差dX=%.2f dZ=%.2f | AABB底沿Y=%.2f vs 顶面Y=%.2f",
			rocket.Name, p2.X, p2.Y, p2.Z, bb2.X, bb2.Y, bb2.Z, top.X, top.Y, top.Z,
			bb2.X - top.X, bb2.Z - top.Z, bb2.Y - sz2.Y / 2, top.Y))
		if math.abs(dy) > 0.05 then
			diagWarn(string.format("[RocketDiag] %s 底部未贴顶面 dy=%.2f", rocket.Name, dy))
		end
		-- 优化项 5：首枚实测的水平补偿写入缓存（同模板克隆体 AABB 相对 Pivot 几何一致）
		if cacheKey then
			local cc = aabbCache[cacheKey] or {}
			cc.dx = dx
			cc.dz = dz
			aabbCache[cacheKey] = cc
		end
	end
	if anchorKeep then anchorKeep.Parent = rocket end
	-- v7.1：最终 PrimaryPart 锚点强制对准最终 AABB 中心（相机围绕点=包围盒中心，等同无 PrimaryPart 模板的官方回退效果）
	ensureRocketPrimary(rocket, cacheKey)
	-- v61：把实际放置朝向记到属性上——飞行自转基准必须读它
	-- （CameraAnchor 的 CFrame 旋转恒为单位，读不出模型真实朝向，会导致飞行中模型固定歪一个角）。
	do
		local _, pyaw, _ = rot:ToOrientation()
		rocket:SetAttribute("PlaceYaw", pyaw)
		rocket:SetAttribute("PlaceRot", rot)   -- v75：重建/升级时复用同一个摆放旋转
	end
	return off
end
-- v6.38 视觉档位缩放：按玩家推力/燃料等级返回统一等比倍率（三轴相同）
--   推力与燃料对"高度"的贡献共同分配整体倍率：两档曲线值平均合成；
--   曲线 mn→1，前期快（1 - (1-t)^p）、后期慢，末档=1（模型保持当前样子）
visualScaleForLevels = function(thrustLv, fuelLv)
	local v = Config.rocketVisual
	local base = (v and v.base) or 1
	local thrustN = (v and v.thrustLevels) or 8
	local fuelN = (v and v.fuelLevels) or 5
	local mn = (v and v.minScale) or (v and v.xzMin) or 0.5
	local p = (v and v.curvePower) or 2
	local function ease(level, n)
		if n <= 1 then return 1 end
		local t = (math.max(1, math.min(level, n)) - 1) / (n - 1)
		return mn + (1 - mn) * (1 - (1 - t) ^ p)
	end
	-- 推力贡献 + 燃料贡献，共同决定整体倍率（平均合成；三轴等比，不再分 XZ/Y）
	local sT = ease(thrustLv or 1, thrustN)
	local sF = ease(fuelLv or 1, fuelN)
	local s = base * (sT + sF) / 2
	return s, s, s
end
visualScaleForProfile = function(profile)
	return visualScaleForLevels(profile and profile.rocketId or 1, profile and profile.fuelId or 1)
end
-- v74：按火箭型号取升级档位（升级跟随火箭；无记录时回退到当前激活档）
local function levelsForType(profile, typeId)
	local up = profile and profile.rocketUpgrades and profile.rocketUpgrades[typeId]
	return (up and up.thrust) or 1,
		(up and up.fuel) or 1
end
-- v6.29 非等比缩放火箭模型（Roblox 无 Model 非等比 API，手动按 Pivot 基准缩放）：
--   逐部件 Size×倍率 + 位置相对 Pivot 偏移×倍率，旋转保持不变；
--   v6.28：缩放前销毁模板静态焊接（WeldConstraint/Weld/Motor6D/Snap/ManualWeld）并强制锚定——
--   静态焊点记录的相对偏移是缩放前的位置，缩放后会把部件拉回原位导致部件间空开/穿插；
--   部件全锚定后位置由 CFrame 决定，删焊点无副作用（飞行焊点是运行时动态创建，不依赖模板焊点）
--   v6.30：修复缩放后部件空开——先整体锚定解散模板克隆后的接触自动装配，再统一缩放；
--   逐个"锚定+改位"时锚定可能延迟生效，移动装配成员会连带拖动整个装配，缩放后部件间出现缝隙；
--   v6.37：空开真正根因=接触自动装配未解散。模板克隆后部件接触形成 Assembly，
--   Anchored 不会解散装配；逐个设 CFrame 时移动装配成员会连带拖动整个装配→位置错乱空开。
--   修复：缩放前把每个部件临时 reparent 到 workspace（脱离装配独立），摆位+缩放后再放回。
scaleRocketVisual = function(rocket, sx, sy, sz)
	if not rocket then return end
	if rocket:IsA("BasePart") then
		rocket.Size = Vector3.new(rocket.Size.X * sx, rocket.Size.Y * sy, rocket.Size.Z * sz)
		return
	end
	if not rocket:IsA("Model") then return end
	-- v6.46：记录 Enter Rocket 挂载父级（缩放期间保留父子关系），缩放完成后恢复，
	-- 避免 reparent 循环破坏挂载关系导致 ensureRocketPrimary 回退到 booster1 轴
	local enterRocket = rocket:FindFirstChild("Enter Rocket", true)
	local mountParent = enterRocket and enterRocket.Parent
	if mountParent and not mountParent:IsA("BasePart") then
		mountParent = nil   -- 非 BasePart 父级不能作为 PrimaryPart 基准
	end
	-- 先快照所有静态焊点再销毁，避免遍历中销毁导致迭代器失效
	local joints = {}
	for _, d in ipairs(rocket:GetDescendants()) do
		if d:IsA("WeldConstraint") or d:IsA("Weld") or d:IsA("Motor6D") or d:IsA("Snap") or d:IsA("ManualWeld") then
			table.insert(joints, d)
		end
	end
	for _, j in ipairs(joints) do
		j:Destroy()
	end
	-- v6.29：把 Union/SolidModel（PartOperation）内的子级 BasePart 移出到模型顶层，避免缩放叠加
	-- v6.46：跳过 Enter Rocket，保留它与挂载父级（中心基准）的父子关系
	repeat
		local moved = false
		for _, d in ipairs(rocket:GetDescendants()) do
			if d:IsA("BasePart") and d.Parent and d.Parent:IsA("PartOperation") and d ~= enterRocket then
				-- v66（关键）：提到 Union 的**父级**，不要一律提到模型根级。
				-- 旧实现 `d.Parent = rocket` 把 Stage2.Part(Union) 里的 5 个引擎宿主从 Stage2 里拔出来
				-- 挂到火箭根下 → 客户端 stageIndexOf 找不到 Stage 祖先，stageIdx=nil →
				-- applyFlame 永远匹配不上，二级引擎火焰永远不亮
				--（用户：“半油分离第一阶段，你也要把第二阶段的火焰打开”）。
				-- v66：不限类型——Union 的父级可能是普通 Part（新模板 Stage2.Body 就是）
				local target = d.Parent.Parent
				if not target then target = rocket end
				d.Parent = target
				moved = true
			end
		end
	until not moved
	-- v6.30：快照全部部件后统一锚定（先解散一切装配再动几何），再按 Pivot 统一缩放
	local parts = {}
	local collides = {}   -- v6.39：快照原始碰撞状态，缩放完恢复（防止火箭整体无碰撞）
	for _, d in ipairs(rocket:GetDescendants()) do
		if d:IsA("BasePart") then
			table.insert(parts, d)
			collides[d] = d.CanCollide
		end
	end
	for _, p in ipairs(parts) do
		p.Anchored = true
		-- v6.32：同时禁用碰撞，防止物理引擎在缩放瞬间因部件穿插/接触推挤部件产生缝隙
		pcall(function() p.CanCollide = false end)
	end
	local pivot = rocket:GetPivot()
	-- v6.37：逐个部件"临时 reparent 到 workspace 顶层 → 独立摆位+改尺寸 → 放回"。
	-- 关键点：模板克隆后相邻部件接触会自动形成 Assembly（接触装配），Anchored=true 并不能解散它；
	-- 缩放循环里设某个部件的 CFrame 时，若它与邻件同属一个装配，引擎会连带拖动整个装配，
	-- 最终所有部件位置互相牵扯、段间空开（缩放后数据反推基准每个部件不同，实证位置被装配弄乱）。
	-- 临时 reparent 让部件脱离原装配成为独立实例，改 CFrame/Size 不再影响任何人；
	-- 放回模型后即使重新接触成装配，位置已正确，且后续 PivotTo 是整体移动，无副作用。
	for _, d in ipairs(parts) do
		local L = pivot:ToObjectSpace(d.CFrame)
		local sPos = Vector3.new(L.Position.X * sx, L.Position.Y * sy, L.Position.Z * sz)
		local targetCF = pivot * CFrame.new(sPos) * CFrame.fromMatrix(Vector3.zero, L.XVector, L.YVector, L.ZVector)
		local targetSize = Vector3.new(d.Size.X * sx, d.Size.Y * sy, d.Size.Z * sz)
		local origParent = d.Parent
		d.Parent = workspace
		d.CFrame = targetCF
		d.Size = targetSize
		-- v6.46：Enter Rocket 放回原挂载父级，保持中心基准父子关系不被破坏
		-- vSep：其余部件放回原父级（StageN 等 Model），避免缩放把 Stage 展平为空壳导致分离失效
		if d == enterRocket and mountParent then
			d.Parent = mountParent
		-- v66（关键）：PartOperation（Union）子件的原父级不是 Model，旧条件会把它回退到
		-- 火箭根级 → Stage2.Part 里的 5 个引擎宿主丢失 Stage 归属（stageIdx=nil），
		-- 二级引擎火焰永远不亮。这里把 PartOperation 也视为合法原父级。
		elseif origParent and origParent ~= rocket and origParent ~= workspace then
			d.Parent = origParent
		else
			d.Parent = rocket
		end
	end
	-- v6.39 修复：缩放完成恢复原始 CanCollide——缩放循环里为了防物理推挤临时全关碰撞，
	-- 不恢复会导致火箭整体没有碰撞体（玩家可穿过、无法站上火箭）。
	-- 部件已全部 Anchored，恢复碰撞不会引发装配连带位移（v6.37 已用临时 reparent 解决装配问题）。
	for _, d in ipairs(parts) do
		pcall(function() d.CanCollide = collides[d] end)
	end
	-- v6.46 修复：reparent 循环把 PrimaryPart 临时移出 Model 再放回时，
	-- Roblox 会自动清除 Model.PrimaryPart 引用（变 nil），导致后续 GetPivot/PivotTo 基准失效；
	-- v23：ensureRocketPrimary 内部重建/复用几何中心锚点（CameraAnchor）并重新对准 AABB 中心，
	-- 缩放后 Pivot/相机基准仍为几何中心；不再恢复模板自带 PrimaryPart（模板实际无 PrimaryPart）。
	ensureRocketPrimary(rocket)
end
-- v75：升级后重建发射台上的那枚（同型号、新倍率），复用原摆放旋转——避免原地缩放破坏朝向
M.rescalePadRocket = function(player, profile)
	if not player or not profile then return end
	local padRocket, padSt
	for rk, st in pairs(rocketStates) do
		if st and not st.background and st.onPad and rk and rk.Parent
			and (st.owner == player.UserId or (profile.launchPad and st.padIdx == profile.launchPad)) then
			padRocket, padSt = rk, st
			break
		end
	end
	if not padRocket or not padSt or padSt.moving or padSt.state ~= "Idle" then return end
	local typeId = padSt.rocketId or padRocket:GetAttribute("RocketId") or 1
	local tLv, fLv = levelsForType(profile, typeId)
	local newS = select(1, visualScaleForLevels(tLv, fLv))
	local curS = padRocket:GetAttribute("VisualScale")
	if not curS or curS <= 0 or math.abs(curS - newS) <= 1e-4 then return end
	local idx = padSt.padIdx or profile.launchPad
	local top = idx and launchPadTopCenter(idx)
	local template = templateForRocketId(typeId, true) or templateForRocketId(typeId)
	if not (top and template) then return end
	local placeRot = padRocket:GetAttribute("PlaceRot")
	if typeof(placeRot) ~= "CFrame" then placeRot = padRocket:GetPivot().Rotation end
	local homeSlot = padSt.homeSlot
	local homeTop = padSt.hangarTop or padRocket:GetAttribute("HomeTop")
	local homeRot = padSt.hangarRot or placeRot
	local oldName = padRocket.Name
	rocketOwners[padRocket] = nil
	rocketStates[padRocket] = nil
	pcall(function() padRocket:Destroy() end)
	local rocket = template:Clone()
	ensureRocketPrimary(rocket, template.Name)
	for _, d in ipairs(rocket:GetDescendants()) do
		if d:IsA("BasePart") then pcall(function() d.Anchored = true end) end
	end
	local sxI, syI, szI = visualScaleForLevels(tLv, fLv)
	scaleRocketVisual(rocket, sxI, syI, szI)
	rocket:SetAttribute("VisualScale", sxI)
	rocket.Name = oldName
	placeRocketOnTop(rocket, top, placeRot, template.Name .. "@" .. string.format("%.4f", sxI))
	rocket:SetAttribute("OwnerName", player.Name)
	rocket:SetAttribute("OwnerUserId", player.UserId)
	rocket:SetAttribute("RocketState", "Idle")
	rocket:SetAttribute("RocketPadIdx", idx)
	rocket:SetAttribute("RocketId", typeId)
	rocket:SetAttribute("RocketTypePrice", (Config.rocketTypePrice and Config.rocketTypePrice[typeId]) or 0)
	rocket:SetAttribute("RocketTypeName", (Config.rocketTypeName and Config.rocketTypeName[typeId]) or tostring(typeId))
	rocket.Parent = workspace
	rocketOwners[rocket] = player.UserId
	rocketStates[rocket] = {
		state = "Idle",
		owner = player.UserId,
		slot = nil,
		level = profile.level,
		rocketId = typeId,
		padIdx = idx,
		homePos = rocket:GetPivot().Position,
		homeCF = rocket:GetPivot(),
		homeSlot = homeSlot,
		hangarTop = homeTop,
		hangarRot = homeRot,
		onPad = true,
	}
	pcall(function()
		rocket:SetAttribute("HomeTop", homeTop)
		rocket:SetAttribute("HomeSlot", homeSlot)
	end)
	ensurePrompt(rocket)
end
-- v8：收集玩家拥有的火箭型号（升序）。数量=min(#ownedRockets, slots)，型号升序仅决定数量/顺序；
-- 展示模型统一由 templateForRocketId 固定为 RocketTemplate_1（商店升级火箭/燃料不改变模型），
-- 因此不再按模板过滤、不输出模板缺失 warn；拥有 6/7 等未做模型的型号也正常进机库/大厅，由 1 号模板展示。
sortedOwnedRocketIds = function(profile)
	local ids = {}
	for id in pairs(profile.ownedRockets or {}) do
		table.insert(ids, id)
	end
	table.sort(ids)
	return ids
end
-- ==================== LaunchSite 场景层级：Pad 分配 / 机库 / 搬运 / 发射台 ====================
-- v6.2 重构：LaunchSite 不再依赖场景预置的 Pad，全部由服务端创建管理——
--   场景只提供 4 个 PlayerSpawn（固定命名 Spawn1~Spawn4）+ 可选锚固背景装饰，
--   其余（Pad 基座/机库库位/道路/搬运标记/重生标记）服务端统一程序化生成，保证数值与层级完全一致。
-- 玩家数据（launchPad=1..4、rocketId、fuelId、ownedRockets 等）由 Server_Data 持久化，
-- 本模块只负责生成/回收场景对象与搬运动画，不直接写存档。
-- 全部由服务端程序化生成；仅当场景中存在同名实例（键名按 Area_<idx> / LaunchPad_<idx>）时复用，否则新建
launchPads = {}        -- 已弃用：场景结构查找不再写入本表（保留空表兼容导出）
launchSiteEnabled = function()
	-- LaunchSite 模式生效前提：Config 开启 且 workspace 存在场景根 Folder（LaunchSite）；纯大厅无 LaunchSite 时自动关闭
	if not Config.launchSite or not Config.launchSite.enabled then return false end
	if not workspace:FindFirstChild(Config.launchSite.folderName or "LaunchSite") then return false end
	return true
end
-- ==================== 场景结构查找（原版语义，不再程序化生成） ====================
-- 发射台/机库/重生点全部读取场景：LaunchSite > Pad_<idx> > LaunchPad / Stock_<slot> / Respawn_<idx>；
-- 仅场景缺失时走兜底坐标，服务端不再创建任何发射台/机库模型。
-- 全局赋值（非 local）：onBoarding 定义较早，运行期引用 padModel，local 会编译失败
padModel = function(idx)
	local root = workspace:FindFirstChild(Config.launchSite.folderName or "LaunchSite")
	if not root then return nil end
	return findChildCI(root, "Pad_" .. idx)
end
-- 前缀匹配（大小写不敏感）：Respawn_ 等
local function findPrefixedCI(parent, prefix)
	if not parent then return nil end
	local low = string.lower(prefix)
	for _, c in ipairs(parent:GetChildren()) do
		if string.lower(c.Name):sub(1, #low) == low then return c end
	end
	return nil
end
local function basePartTopCenter(part)
	if not part then return nil end
	if part:IsA("BasePart") then
		return Vector3.new(part.Position.X, part.Position.Y + part.Size.Y / 2, part.Position.Z)
	end
	local cf, sz = part:GetBoundingBox()
	return Vector3.new(cf.Position.X, cf.Position.Y + sz.Y / 2, cf.Position.Z)
end
-- 发射台顶面中心（火箭底部基准；读 Pad_N 内 LaunchPad 部件顶面，缺失回退 Pad 包围盒/原点兜底）
launchPadTopCenter = function(idx)
	local padM = padModel(idx)
	if padM then
		local lp = findChildCI(padM, "LaunchPad")
		local top = basePartTopCenter(lp)
		if top then
			diagWarn(string.format("[RocketDiag] launchPadTopCenter(%d) 命中 LaunchPad：%s（%s）top=%.2f,%.2f,%.2f",
				idx, lp.Name, lp.ClassName, top.X, top.Y, top.Z))
			return top
		end
		diagWarn(string.format("[RocketDiag] launchPadTopCenter(%d) 未找到 LaunchPad，回退 Pad 整体包围盒", idx))
		top = basePartTopCenter(padM)
		if top then return top end
	end
	diagWarn(string.format("[RocketDiag] launchPadTopCenter(%d) 场景缺失，回退原点网格", idx))
	return Vector3.new(0, 2, 0)
end
-- 重生点坐标（读 Pad_N 内 Respawn_<idx>；未精确命中时取任意 Respawn_* 前缀；场景缺失返回 nil）
respawnPos = function(idx)
	local padM = padModel(idx)
	if padM then
		local rp = findChildCI(padM, "Respawn_" .. idx)
		if not rp then rp = findPrefixedCI(padM, "Respawn_") end
		if rp then
			if rp:IsA("BasePart") then return rp.Position end
			local cf = rp:GetBoundingBox()
			return cf.Position
		end
	end
	return nil
end
-- 机库库位顶面中心（原版语义：读 Pad_N 内 Stock_<slot> 部件顶面，缺失回退发射台中心）
local function hangarSlotTop(idx, slot)
	local padM = padModel(idx)
	if padM then
		local s = findChildCI(padM, "Stock_" .. slot)
		local top = basePartTopCenter(s)
		if top then
			diagWarn(string.format("[RocketDiag] stockTopCenter(%d,%d) 命中库位：%s（%s）top=%.2f,%.2f,%.2f",
				idx, slot, s.Name, s.ClassName, top.X, top.Y, top.Z))
			return top
		end
		diagWarn(string.format("[RocketDiag] stockTopCenter(%d,%d) 未找到库位 Stock_%d，回退发射台中心", idx, slot, slot))
	end
	return launchPadTopCenter(idx)
end
-- ==================== v62：按场景自身的朝向摆火箭 ====================
-- 场景里每个 Pad_N / Stock_N **都单独旋转过**，而且它们的 LookVector 精确指向圆心
-- （实测 8 个 Pad + 32 个 Stock，dot=0.98~0.99）。
-- 旧实现用「世界原点反推方向」，忽略了场景自身的轴向，所以每个 Pad 摆出来都“差一个角”。
-- 现在一律读 Pad / Stock 自己的 LookVector 作为「朝向圆心」基准。
local function flatDirOf(part)
	if not part then return nil end
	local cf = part.CFrame
	local look = Vector3.new(cf.LookVector.X, 0, cf.LookVector.Z)
	if look.Magnitude < 1e-3 then return nil end
	return look.Unit
end

-- 发射台朝向（水平单位向量，指向圆心）
launchPadDir = function(idx)
	local padM = padModel(idx)
	if not padM then return nil end
	return flatDirOf(findChildCI(padM, "LaunchPad"))
end

-- 机库库位朝向（优先读 Stock_N，缺失回退发射台）
hangarSlotDir = function(idx, slot)
	local padM = padModel(idx)
	if not padM then return nil end
	return flatDirOf(findChildCI(padM, "Stock_" .. slot)) or flatDirOf(findChildCI(padM, "LaunchPad"))
end

-- v62（用户拍板）：模型局部 **+X 朝向中心**（旧版是 -X）。
-- 推导：lookAt 让局部 -Z 指向 dir；再绕 Y 转 +90°，+X 落到 -Z 的位置，被 lookAt 带走。
local function facingRot(dir)
	if not dir then return CFrame.new() end
	local flat = Vector3.new(dir.X, 0, dir.Z)
	if flat.Magnitude < 1e-3 then return CFrame.new() end
	return CFrame.lookAt(Vector3.zero, flat.Unit) * CFrame.Angles(0, math.pi / 2, 0)
end
-- v75：同一个 Pad 上「机库槽位 / 发射台」统一使用同一个摆放朝向（只平移、不旋转）。
-- 以发射台 LaunchPad 的朝向为准；场景缺失时回退单位旋转。
local function padPlacementRot(idx)
	local dir = launchPadDir(idx)
	return (dir and facingRot(dir)) or CFrame.new()
end

-- 玩家机库内某槽位是否已被占用（部署时用于跳过已占用槽位）
local function hangarSlotOccupied(idx, slot)
	local top = hangarSlotTop(idx, slot)
	for _, rk in ipairs(workspace:GetDescendants()) do
		if rk:IsA("Model") and rk:GetAttribute("RocketPadIdx") == idx then
			local p = rk:GetPivot().Position
			local d = Vector3.new(p.X - top.X, 0, p.Z - top.Z).Magnitude
			if d < 3 then
				return true
			end
		end
	end
	return false
end
-- 发射台/机库/重生点全部读取场景结构（原版语义，不程序化生成）：
--   LaunchSite > Pad_<idx> > LaunchPad（发射台顶面）/ Stock_<slot>（机库库位）/ Respawn_<idx>（重生点）
-- 场景缺少 Pad_<idx> 时返回 nil，由调用方走兜底坐标（不创建任何模型）
ensureLaunchPadForPlayer = function(player, idx)
	idx = idx or 1
	local pad = padModel(idx)
	if not pad then
		swarn(string.format("[RocketIncremental] 场景缺少 Pad_%d（%s 下未找到），发射台/机库回退兜底坐标", idx, tostring(Config.launchSite and Config.launchSite.folderName or "LaunchSite")))
	end
	return pad
end
-- ==================== Pad 分配（随机空位） ====================
-- v-next 修复：拆分版丢失了原版 Core.ensureLaunchPad 的「按空位分配」逻辑，
-- 旧实现是 `profile.launchPad or 1` → 所有玩家都被塞到 Pad_1，多人时火箭全挤在一个台子上。
-- 这里补回分配：随机挑一个当前没被占用的 Pad（不是按顺序，避免玩家 1/2/3 固定扎堆 1/2/3 号）。
local function occupiedPadSet()
	local used = {}
	for _, prof in pairs(profiles) do
		if prof and prof.launchPad then
			used[prof.launchPad] = true
		end
	end
	return used
end
local function pickRandomFreePad()
	local used = occupiedPadSet()
	local free = {}
	for i = 1, (Config.launchSite and Config.launchSite.maxPads) or 8 do
		if padModel(i) and not used[i] then
			table.insert(free, i)
		end
	end
	if #free == 0 then return nil end
	return free[math.random(#free)]
end
-- 清掉某 Pad 上遗留的背景火箭：该 Pad 之前是「无玩家区域」被背景火箭占位过，
-- 现在分配给了玩家，要先腾空库位，否则玩家的机库火箭会和背景火箭重叠。
local function clearBackgroundRocketsOnPad(idx)
	for rk, st in pairs(rocketStates) do
		if st and st.background and st.padIdx == idx then
			rocketStates[rk] = nil
			pcall(function()
				if rk and rk.Parent then rk:Destroy() end
			end)
		end
	end
end
-- 场景初始化（原版语义）：不创建任何 Pad/机库容器，仅按场景结构补充背景火箭装饰——
-- 每个 Pad_N 的机库库位 Stock_1..4 各摆 1 个专属模板（RocketTemplate_1..4，forceExact=true），
-- 玩家火箭由 spawnHallRocketsFor 部署到对应场景槽位。
-- 原版 ensureLaunchSiteSpawn(player) 另一关键职责：角色生成/重生即传送到其 Pad 重生点
-- （进入游戏也在此出生），恢复该语义——玩家出生不再停留在默认 SpawnLocation。
ensureLaunchSiteSpawn = function(player)
	if not launchSiteEnabled() then return end
	-- 出生/重生传送：读 Pad_N 内 Respawn_<idx>，角色生成后传送到该点（原版逻辑）
	local function teleportToRespawn()
		local profile = getProfile(player)
		local idx = profile and profile.launchPad
		local pos = idx and respawnPos(idx)
		if not pos then
			diagWarn(string.format("[RocketDiag] 出生/重生传送跳过：launchPad=%s 无可用重生点", tostring(idx)))
			return
		end
		local char = player.Character
		local hrp = char and char:FindFirstChild("HumanoidRootPart")
		if hrp then
			hrp.CFrame = CFrame.new(pos + Vector3.new(0, 1, 0))
			diagWarn(string.format("[RocketDiag] 出生/重生传送到 Pad%d 重生点 %s", idx or -1, tostring(pos)))
		end
	end
	local function bindSpawn(char)
		local hrp = char:WaitForChild("HumanoidRootPart", 10)
		if hrp then
			task.wait(0.1)   -- 等角色加载稳定再传送
			teleportToRespawn()
		end
	end
	if player.Character then bindSpawn(player.Character) end
	-- v-next：防重复绑定。这个函数在登机/重生/换 Pad 等多条链路都可能被调到，
	-- 每调一次就多一个 CharacterAdded 监听，重生时角色会被传送 N 次（表现：走两步被拉回去一次）。
	if not player:GetAttribute("RocketSpawnBound") then
		player:SetAttribute("RocketSpawnBound", true)
		player.CharacterAdded:Connect(bindSpawn)
	end
	-- 背景火箭只补无人 Pad（原版 fillLaunchPad(idx, nil) 语义）：玩家已分配 Pad 由 spawnHallRocketsFor 部署玩家火箭，避免背景火箭与机库火箭重叠
	-- 优化项 3：整段移入 task.spawn 后台执行，不阻塞 LoadCharacter/主链路
	task.spawn(fillBackgroundRockets)
end
-- 玩家离开/重置时清理背景火箭（发射台/机库为场景结构，不回收；玩家火箭由 spawnHallRocketsFor 下轮重建）
removeLaunchPadsFor = function()
	for rk, st in pairs(rocketStates) do
		if st and st.background then
			if rk and rk.Parent then rk:Destroy() end
			rocketStates[rk] = nil
		end
	end
end
-- ==================== 无玩家 Pad 背景火箭填充 ====================
-- v-next：抽成独立函数（全局赋值，因为 ensureLaunchSiteSpawn 定义在前、运行期引用）——
--   ① 玩家进服时补背景；② 玩家离开后 removeLaunchPadsFor 会清空全部背景，必须补回来，
--   否则空 Pad 上没火箭，无玩家区域的自动发射（Server_Ambient）就没火箭可用。
-- 只补「当前没有任何玩家占用」的 Pad；已占用 Pad 由 spawnHallRocketsFor 部署玩家自己的火箭。
fillBackgroundRockets = function()
	-- v-next：随机分配后每个玩家占的 Pad 不同，背景填充必须跳过「所有已被玩家占用的 Pad」，
	-- 不能只跳过当前玩家的——否则会把背景火箭补到别的玩家台上，和玩家机库火箭重叠。
	local usedPads = occupiedPadSet()
	-- 优化项 4：背景查重改查 rocketStates 索引（O(1)，不再反复遍历 workspace）
	local bgIndex = {}
	for rk2, st2 in pairs(rocketStates) do
		if st2 and st2.background then
			bgIndex[(st2.padIdx or 0) .. ":" .. (st2.slot or 0)] = true
		end
	end
	for i = 1, (Config.launchSite and Config.launchSite.maxPads) or 4 do
		if padModel(i) and not usedPads[i] then
			for slot = 1, (Config.launchSite and Config.launchSite.slotsPerPad) or 4 do
				local t = templateForRocketId(slot, true)
				if t and not bgIndex[i .. ":" .. slot] then
					local top = hangarSlotTop(i, slot)
					if top then
						local rk = t:Clone()
												for _, d in ipairs(rk:GetDescendants()) do
							if d:IsA("BasePart") then
								pcall(function() d.Anchored = true end)
							end
						end
						rk.Name = string.format("BgRocket_%d_%d_%s", i, slot, t.Name)
						placeRocketOnTop(rk, top, facingRot(hangarSlotDir(i, slot)), t.Name)   -- v62：按 Stock 自身朝向 +X 朝圆心
						rk:SetAttribute("RocketBackground", true)
						rk:SetAttribute("RocketPadIdx", i)
						rk:SetAttribute("RocketSlot", slot)
						rk:SetAttribute("RocketId", slot)
						rk:SetAttribute("RocketTypePrice", (Config.rocketTypePrice and Config.rocketTypePrice[slot]) or 0)
						rk:SetAttribute("RocketTypeName", (Config.rocketTypeName and Config.rocketTypeName[slot]) or tostring(slot))
						rk.Parent = workspace
						ensureBuyPrompt(rk)
						-- 登记为背景火箭（不可交互不可用，onBoarding 会拒绝）；slot 字段供背景查重索引使用
						rocketStates[rk] = { state = "Background", background = true, padIdx = i, slot = slot, homePos = rk:GetPivot().Position, homeCF = rk:GetPivot() }
					end
				end
			end
		end
	end
end
-- ==================== 玩家火箭部署与机库生成（LaunchSite 玩家专属火箭） ====================
-- 玩家登录 LaunchSite 时：按场景机库库位（Pad_N > Stock_<slot> 顶面）生成已解锁火箭
-- （RocketTemplate_1 统一模型），默认第一枚自动搬运到发射台（startLaunchMove），
-- 火箭在 Pad 上直接可登机。场景结构由设计师摆放，服务端不创建任何发射台/机库容器。
-- v6.44 修复：火箭部署前先 PivotTo 临时位（几何确定）再测量 AABB 下沿偏移——
-- 克隆未放置模型的 GetBoundingBox 受装配/锚定影响测量不可靠（上轮"悬空火箭"根治点），
-- 全部部署走 placeRocketOnTop（三步稳定放置），保证 AABB 下沿贴目标顶面。
spawnHallRocketsFor = function(player)
	local profile = getProfile(player)
	if not profile then return end
	if not launchSiteEnabled() then return end
	-- Pad 分配：已有且场景存在就沿用；否则随机挑一个空闲 Pad（分配结果写回 profile，重生/复位链路依赖它）
	local idx = profile.launchPad
	if not idx or not padModel(idx) then
		idx = pickRandomFreePad()
		if not idx then
			idx = 1
			swarn(string.format("[RocketIncremental] Pad 已满：%s 无空闲 Pad，回退 Pad_1（会与其他玩家共用）", player.Name))
		end
		profile.launchPad = idx
		diagWarn(string.format("[RocketDiag] 随机分配 Pad：%s -> Pad_%d", player.Name, idx))
	end
	-- 腾空该 Pad 上可能残留的背景火箭（该 Pad 之前无人时被背景填充过）
	clearBackgroundRocketsOnPad(idx)
	-- 清掉本 Pad 上的背景装饰火箭（玩家自己的火箭要占这些槽位，否则同型号会出现两枚）
	for _, bgRk in ipairs(workspace:GetDescendants()) do
		if bgRk:IsA("Model") and bgRk:GetAttribute("RocketBackground") == true and bgRk:GetAttribute("RocketPadIdx") == idx then
			rocketStates[bgRk] = nil
			pcall(function() bgRk:Destroy() end)
		end
	end
	-- 重建玩家火箭：保留当前 Pad 的 Pad 火箭，销毁所有旧机库火箭/其他 Pad 残留
	for _, stale in ipairs(workspace:GetDescendants()) do
		if stale:IsA("Model") and stale:GetAttribute("OwnerUserId") == player.UserId
			and stale:GetAttribute("RocketBackground") ~= true then
			local st = rocketStates[stale]
			local idle = (not st) or st.state == "Idle"
			local slot = stale:GetAttribute("RocketSlot")
			local padIdx = stale:GetAttribute("RocketPadIdx")
			if idle and not (slot == nil and padIdx == idx) then
				rocketOwners[stale] = nil
				rocketStates[stale] = nil
				pcall(function() stale:Destroy() end)
			end
		end
	end
	-- 校验场景 Pad_<idx> 存在（不存在仅警告，后续槽位查找走兜底坐标）
	ensureLaunchPadForPlayer(player, idx)
	-- 收集玩家已解锁火箭型号（升序；玩家展示统一 1 号模板）
	local ids = sortedOwnedRocketIds(profile)
	-- 机库容器（已不再创建；机库火箭直接放 workspace，槽位几何读场景 Stock_<slot>）
	local ls = workspace:FindFirstChild("LaunchSite")
	local area = ls and ls:FindFirstChild("Area_" .. idx)
	local hc = area and area:FindFirstChild("HangarContainer")
	-- 机库槽位索引与横向偏移（每槽最多 8 枚，超出换列间隔 12）
	local function slotCoord(slotInx)
		local top = hangarSlotTop(idx, slotInx)
		return top, slotInx
	end
	-- ===== 优化项 4：一次 GetDescendants 收集本 Pad 全部火箭（机库按 RocketSlot、发射台按无槽位），
	-- 消除原版 4 次全场景遍历；背景火箭按 RocketBackground 排除（背景查重已改 rocketStates 索引） =====
	local padRockets = {}
	local anyOnPad = nil
	for _, rk in ipairs(workspace:GetDescendants()) do
		if rk:IsA("Model") and rk:GetAttribute("RocketPadIdx") == idx and rk:GetAttribute("RocketBackground") ~= true then
			local sl = rk:GetAttribute("RocketSlot")
			if sl then
				if not padRockets[sl] then padRockets[sl] = rk end
			else
				if not anyOnPad then anyOnPad = rk end
			end
		end
	end
	local existing = padRockets
	-- ===== 优化项 1：instantRocketOnPad 快捷路径（原版 Core fillLaunchPad 语义） =====
	-- 只摆 1 枚玩家火箭到发射台顶面，跳过机库循环与首枚搬运（instant 模式机库不填充，与 Core 一致）
	-- 型号 → 固定机库槽位：与背景机库一致，1→slot1、2→slot2、3→slot3、4→slot4；空槽留空
	local FIXED_SLOT = { [1] = 1, [2] = 2, [3] = 3, [4] = 4 }
	local ownedBySlot = {}
	local maxType = 0
	for id in pairs(profile.ownedRockets or {}) do
		local slot = FIXED_SLOT[id]
		if slot then ownedBySlot[slot] = id end
		if id > maxType then maxType = id end
	end
	local padWant = nil   -- 发射台已占用哪个型号（机库填充要跳过它）
	local padSlot = nil   -- 它的固定槽位（归位时用）
	-- v73：非 instant 模式也要保留“当前在发射台上的那枚”，否则刷新时会在机库重建一份重复火箭
	if anyOnPad and not (Config.test and Config.test.instantRocketOnPad) then
		local stC = rocketStates[anyOnPad]
		padWant = (stC and stC.rocketId) or anyOnPad:GetAttribute("RocketId")
		padSlot = stC and (stC.homeSlot or stC.slot) or anyOnPad:GetAttribute("HomeSlot")
	end
	if Config.test and Config.test.instantRocketOnPad then
		-- 2026-11-30（用户要求）：instant 模式固定让最高型号上台；台上不是最高就重建
		if anyOnPad and (tonumber(anyOnPad:GetAttribute("RocketId")) or 0) ~= maxType then
			rocketOwners[anyOnPad] = nil
			rocketStates[anyOnPad] = nil
			pcall(function() if anyOnPad.Parent then anyOnPad:Destroy() end end)
			anyOnPad = nil
		end
		if anyOnPad then
			-- v73：发射台已有火箭 → 保留玩家当前这枚（飞行结束/解锁刷新时不换回默认型号）
			local stC = rocketStates[anyOnPad]
			padWant = (stC and stC.rocketId) or anyOnPad:GetAttribute("RocketId")
			padSlot = stC and (stC.homeSlot or stC.slot) or anyOnPad:GetAttribute("HomeSlot")
			-- v74：按该型号自己的升级档位比较缩放（升级跟随火箭）
			local tLv0, fLv0 = levelsForType(profile, padWant)
			local keepS = select(1, visualScaleForLevels(tLv0, fLv0))
			local curS = anyOnPad:GetAttribute("VisualScale")
			if curS and math.abs(curS - keepS) <= 1e-4 then
				diagWarn(string.format("[RocketDiag] instant：Pad_%d 保留发射台现有火箭（型号 %s）", idx, tostring(padWant)))
			else
				-- 缩放倍率变化（升级过）：按同型号重建，保留固定槽位映射
				if not padWant then padWant = (maxType ~= 0 and maxType) or 1 end
				if not padSlot then padSlot = FIXED_SLOT[padWant] end
				rocketOwners[anyOnPad] = nil
				rocketStates[anyOnPad] = nil
				pcall(function() if anyOnPad.Parent then anyOnPad:Destroy() end end)
				anyOnPad = nil
			end
		else
			-- 发射台空：默认放最高型号，槽位用它的固定槽位
			padWant = (maxType ~= 0 and maxType) or 1
			padSlot = FIXED_SLOT[padWant]
		end
		local want = padWant
		-- v74：按该型号的升级档位算缩放（升级跟随火箭）
		local tLvI, fLvI = levelsForType(profile, want)
		local sxI, syI, szI = visualScaleForLevels(tLvI, fLvI)
		local template = (not anyOnPad) and want and (templateForRocketId(want, true) or templateForRocketId(want)) or nil
		local top = template and launchPadTopCenter(idx)
		if template and top then
			local rocket = template:Clone()
			ensureRocketPrimary(rocket, template.Name)
			for _, d in ipairs(rocket:GetDescendants()) do
				if d:IsA("BasePart") then
					pcall(function() d.Anchored = true end)
				end
			end
			-- v6.47：应用视觉档位缩放（三轴等比；满级=当前模型尺寸），记录倍率供升级刷新比较
			scaleRocketVisual(rocket, sxI, syI, szI)
			rocket:SetAttribute("VisualScale", sxI)
			rocket.Name = string.format("LaunchRocket_%d_1_%s", idx, template.Name)
			-- v6.47：缓存 key 必须绑定缩放倍率——offY 是 AABB 下沿绝对偏移，缩放后复用未缩放模板的缓存会贴地穿模
			-- v60：rot 传 nil → placeRocketOnTop 内部用 facingCenterRot（模型 -X 朝圆心）
			-- v74：发射台初始火箭保持它在库房槽位里的朝向（后续登机/起飞不再改变朝向）
			local padPlaceRot = padPlacementRot(idx)
			placeRocketOnTop(rocket, top, padPlaceRot, template.Name .. "@" .. string.format("%.4f", sxI))
			rocket:SetAttribute("OwnerName", player.Name)
			rocket:SetAttribute("OwnerUserId", player.UserId)
			rocket:SetAttribute("RocketState", "Idle")
			rocket:SetAttribute("RocketPadIdx", idx)
			rocket:SetAttribute("RocketId", want)
			rocket:SetAttribute("RocketTypePrice", (Config.rocketTypePrice and Config.rocketTypePrice[want]) or 0)
			rocket:SetAttribute("RocketTypeName", (Config.rocketTypeName and Config.rocketTypeName[want]) or tostring(want))
			rocket.Parent = workspace
			rocketOwners[rocket] = player.UserId
			rocketStates[rocket] = {
				state = "Idle",
				owner = player.UserId,
				slot = 1,
				level = profile.level,
				rocketId = want,
				padIdx = idx,
				homePos = rocket:GetPivot().Position,
				homeCF = rocket:GetPivot(),
				-- v70: fixed hangar slot for this rocket (used when it returns from the pad)
				homeSlot = padSlot,
				hangarTop = padSlot and hangarSlotTop(idx, padSlot) or rocket:GetPivot().Position,
				hangarRot = padPlacementRot(idx),
				onPad = true,
			}
			rocket:SetAttribute("HomeTop", padSlot and hangarSlotTop(idx, padSlot) or top)
			rocket:SetAttribute("HomeSlot", padSlot)
			ensurePrompt(rocket)
			diagWarn(string.format("[RocketDiag] instant 快捷路径命中：Pad_%d 玩家 %s 发射台直摆 1 枚（型号 %s），跳过机库循环/首枚搬运", idx, player.Name, tostring(want)))
		end
	end
	-- 生成机库火箭：型号固定槽位，空槽留空
	local firstHangar, bestHangarId = nil, 0
	for slot = 1, 4 do
		local idAtSlot = ownedBySlot[slot]
		if idAtSlot and idAtSlot ~= padWant then
			local top, slotInx = slotCoord(slot)
			local template = templateForRocketId(idAtSlot, true) or templateForRocketId(idAtSlot)
			if template and top then
				local tLvW, fLvW = levelsForType(profile, idAtSlot)
				local sxW, syW, szW = visualScaleForLevels(tLvW, fLvW)
				local rocket = template:Clone()
				ensureRocketPrimary(rocket, template.Name)
				for _, d in ipairs(rocket:GetDescendants()) do
					if d:IsA("BasePart") then pcall(function() d.Anchored = true end) end
				end
				scaleRocketVisual(rocket, sxW, syW, szW)
				rocket:SetAttribute("VisualScale", sxW)
				rocket.Name = string.format("HangarRocket_%d_%d_%s", idx, slot, template.Name)
				placeRocketOnTop(rocket, top, padPlacementRot(idx), template.Name .. "@" .. string.format("%.4f", sxW))
				rocket:SetAttribute("OwnerUserId", player.UserId)
				rocket:SetAttribute("OwnerName", player.Name)
				rocket:SetAttribute("RocketSlot", slot)
				rocket:SetAttribute("RocketState", "Idle")
				rocket:SetAttribute("RocketPadIdx", idx)
				rocket:SetAttribute("RocketId", idAtSlot)
				rocket:SetAttribute("RocketTypePrice", (Config.rocketTypePrice and Config.rocketTypePrice[idAtSlot]) or 0)
				rocket:SetAttribute("RocketTypeName", (Config.rocketTypeName and Config.rocketTypeName[idAtSlot]) or tostring(idAtSlot))
				if hc then rocket.Parent = hc else rocket.Parent = workspace end
				rocketOwners[rocket] = player.UserId
				rocketStates[rocket] = {
					state = "Idle",
					owner = player.UserId,
					slot = slot,
					level = profile.level,
					rocketId = idAtSlot,
					padIdx = idx,
					homePos = rocket:GetPivot().Position,
					homeCF = rocket:GetPivot(),
					homeSlot = slot,
					hangarTop = top,
					hangarCF = rocket:GetPivot(),
					hangarTopAttr = top,
					hangarCacheKey = template.Name .. "@" .. string.format("%.4f", sxW),
					hangarRot = padPlacementRot(idx),
					onPad = false,
				}
				rocket:SetAttribute("HomeTop", top)
				rocket:SetAttribute("HomeSlot", slot)
				ensurePrompt(rocket)
				if not firstHangar or idAtSlot > bestHangarId then
					-- 2026-11-30：自动搬运选“最新/最高型号”的那枚，不再固定第一枚
					firstHangar = rocket
					bestHangarId = idAtSlot
				end
			end
		end
	end
	-- 2026-11-30（用户拍板）：正常玩家不做自动上台——火箭由玩家交互/登机时再搬运到发射台。
	-- instantRocketOnPad 测试模式已在上方直接把最高型号摆到发射台，不走这里。
	-- 异步搬运完成后再校验一次：每种型号只保留一枚（Pad 优先，否则固定机库槽位）
	task.delay(0.8, function()
		local padType = nil
		for _, m in ipairs(workspace:GetDescendants()) do
			if m:IsA("Model") and m:GetAttribute("OwnerUserId") == player.UserId and m:GetAttribute("RocketBackground") ~= true then
				local st = rocketStates[m]
				if st and st.onPad then padType = tonumber(m:GetAttribute("RocketId")) end
			end
		end
		local kept = {}
		for _, m in ipairs(workspace:GetDescendants()) do
			if m:IsA("Model") and m:GetAttribute("OwnerUserId") == player.UserId and m:GetAttribute("RocketBackground") ~= true then
				local st = rocketStates[m]
				local type = tonumber(m:GetAttribute("RocketId"))
				local slot = tonumber(m:GetAttribute("RocketSlot"))
				local onPad = st and st.onPad
				local keep = true
				if onPad then
					if kept[type] then keep = false else kept[type] = true end
				else
					if type == padType or slot ~= FIXED_SLOT[type] or kept[type] then
						keep = false
					else
						kept[type] = true
					end
				end
				if not keep then
					rocketOwners[m] = nil
					rocketStates[m] = nil
					pcall(function() m:Destroy() end)
				end
			end
		end
	end)
	-- v74：老档迁移——从未有过按型号升级记录时，把旧 profile 档位记到发射台型号上
	profile.rocketUpgrades = profile.rocketUpgrades or {}
	if next(profile.rocketUpgrades) == nil and (profile.rocketId or 1) > 1 then
		local padType = nil
		for rk, st in pairs(rocketStates) do
			if st and not st.background and st.onPad and st.padIdx == idx and rk.Parent then
				padType = st.rocketId or rk:GetAttribute("RocketId")
				break
			end
		end
		if padType then
			profile.rocketUpgrades[padType] = { thrust = profile.rocketId, fuel = profile.fuelId or 1 }
		end
	end
	-- v74：激活档位跟随发射台上的那枚（商店升级数据跟随火箭）
	for rk, st in pairs(rocketStates) do
		if st and not st.background and st.onPad and st.padIdx == idx and rk.Parent then
			if M.syncActiveUpgrades then
				pcall(function() M.syncActiveUpgrades(profile, st.rocketId or rk:GetAttribute("RocketId")) end)
			end
			break
		end
	end
	pcall(function() if M.pushInit then M.pushInit(player, profile) end end)
	-- Pad 刚确定（含异步读档后重新分配的情况）→ 立刻把 Deck_N / AirWall_N 刷成这个玩家，
	-- 不等 5 秒轮询，避免"玩家分到 Pad_4、信息牌还留在 Pad_3"
	pcall(refreshPlayerInfo)
end
-- ==================== 搬运路径（机库 → 道路中心线 → 发射台中心） ====================
-- v-next 修复老 bug：旧实现是「机库位置 → 发射台位置」一条直线插值，火箭会斜穿机库边缘/道路，
-- 看着像在半空平移穿模。按场景真实几何（见 console_generate_launch）改成分段路径：
--   机库库位 Stock_1..4 在道路两侧（切向 ±17.5），道路是沿 Pad 径向的一条 50×10 长条
--   （中心线 = 从圆心到 Pad 中心的那条半径线）。所以正确走法是：
--     ① 垂直抬升到抬升高度（高过机库里的其它火箭）
--     ② 水平切向移动到「道路中心线」上（同半径处，切向偏移归零）
--     ③ 沿道路中心轴（径向）移动到发射台中心正上方
--     ④ 垂直落到发射台顶面
-- 分段时长取 Config.launchSite.moveRaiseTime / moveRoadEntry / moveRoadTravel / moveDropTime，
-- 再按 moveDuration 等比缩放，保证总时长仍等于配置的 moveDuration。
launchMovePath = function(rk, padIdx)
	local padTop = launchPadTopCenter(padIdx)
	if not rk or not rk.Parent or not padTop then return nil end
	local from = rk:GetPivot()
	local dirX, dirZ = padTop.X, padTop.Z
	local rPad = math.sqrt(dirX * dirX + dirZ * dirZ)
	if rPad < 1e-3 then return nil end
	dirX, dirZ = dirX / rPad, dirZ / rPad
	-- 火箭当前所在位置的径向分量（沿道路轴的投影）= 道路中心线上的对应点
	local radial = from.Position.X * dirX + from.Position.Z * dirZ
	local liftH = (Config.launchSite and Config.launchSite.moveLiftHeight) or 30
	-- AABB 下沿贴台面：Pivot 目标 Y = 顶面 + Pivot→AABB下沿偏移
	-- v-next 修复：抬升高度必须按「火箭底面」算固定值——不同型号/不同缩放的火箭 Pivot 偏移不同，
	-- 若直接让 Pivot 落在固定 Y，大火箭底部会更低、小火箭会更高，看起来抬升高度不一致。
	-- 这里先量 offY，再把 Pivot 抬到 (台面 + 固定高度 + offY)，保证所有火箭的**底面**都在同一高度。
	-- v60：用**世界 AABB**（OBB 的 size.Y 不是世界高度；新模板抬升/落位会算错→悬空或穿模）
	local bbC, bbS = worldAABB(rk, "CameraAnchor")
	local offY = 0
	if bbS then
		offY = from.Position.Y - (bbC.Y - bbS.Y / 2)
	end
	-- v61（用户拍板）：抬升高度必须越过机库区**所有**火箭（含背景火箭），否则水平段直接穿模。
	-- 旧逻辑只用 moveLiftHeight（Config 里是 6），火箭只抬 6 studs 就横移，
	-- 必然穿过旁边 16~75 studs 高的火箭/机库结构（用户看到“下降到一半就穿过去”）。
	-- v68（用户拍板）：抬升高度固定 = 一个角色身高（Config.moveLiftHeight，默认 6），
	-- 不再按“机库区最高火箭 + 6”抬升——旧逻辑会把 75 studs 高的土星五号抬到 80+，
	-- 看起来像“火箭自己飞上天”。
	local liftClear = padTop.Y + math.max(4, liftH)
	local liftY = liftClear + offY   -- offY = Pivot 相对箭底的偏移，保证“箭底”到 liftClear
	local p0 = from.Position
	return {
		rot = facingRot(launchPadDir(padIdx)) or facingCenterRot(padTop),   -- v62：+X 朝圆心（按发射台自身轴向）
		p0 = p0,
		p1 = Vector3.new(p0.X, liftY, p0.Z),                            -- 机库正上方
		p2 = Vector3.new(dirX * radial, liftY, dirZ * radial),          -- 道路中心线（同半径）
		p3 = Vector3.new(dirX * rPad, liftY, dirZ * rPad),              -- 发射台中心正上方
		p4 = Vector3.new(padTop.X, padTop.Y + offY, padTop.Z),          -- 落位（底部贴台面）
	}
end
-- 按路径分段插值播放搬运（每段 smoothstep）。abortFn 返回 true 时中断并返回 false。
-- 玩家搬运与无玩家区域的机器人搬运共用这一份实现，保证两条链路动作完全一致。
animateMoveToPad = function(rk, padIdx, abortFn)
	local path = launchMovePath(rk, padIdx)
	if not path then return false end
	local ls = Config.launchSite or {}
	local tRaise  = math.max(0.05, ls.moveRaiseTime or 1)
	local tEntry  = math.max(0.05, ls.moveRoadEntry or 1)
	local tTravel = math.max(0.05, ls.moveRoadTravel or 1.5)
	local tDrop   = math.max(0.05, ls.moveDropTime or 0.5)
	local sum = tRaise + tEntry + tTravel + tDrop
	local total = math.max(0.2, ls.moveDuration or sum)
	local k = total / sum
	local segs = {
		{ a = path.p0, b = path.p1, t = tRaise * k },
		{ a = path.p1, b = path.p2, t = tEntry * k },
		{ a = path.p2, b = path.p3, t = tTravel * k },
		{ a = path.p3, b = path.p4, t = tDrop * k },
	}
	for _, seg in ipairs(segs) do
		local t0 = os.clock()
		while true do
			if abortFn and abortFn() then return false end
			if not rk.Parent then return false end
			local a = math.clamp((os.clock() - t0) / seg.t, 0, 1)
			local e = a * a * (3 - 2 * a)
			pcall(function() rk:PivotTo(CFrame.new(seg.a:Lerp(seg.b, e)) * path.rot) end)
			if a >= 1 then break end
			RunService.Heartbeat:Wait()
		end
	end
	return true
end
-- v70：通用搬运——把火箭沿确定路径搬到任意指定位置（不是瞬移）。
-- 用于「发射台那枚回自己的固定槽位」与「机库那枚去发射台」两个方向。
local function animateMoveToTarget(rk, target, targetRot, abortFn, cacheKey, exactPivot)
	if not rk or not rk.Parent or not target then return false end
	local targetCF = (typeof(target) == "CFrame") and target or nil
	local targetPos = targetCF and targetCF.Position or target
	local from = rk:GetPivot()
	local ls = Config.launchSite or {}
	local liftH = ls.moveLiftHeight or 6
	local bbC, bbS = worldAABB(rk, "CameraAnchor")
	local offY, dx, dz = 0, 0, 0
	if bbS then
		offY = from.Position.Y - (bbC.Y - bbS.Y / 2)
		dx = from.Position.X - bbC.X
		dz = from.Position.Z - bbC.Z
	end
	local liftY = targetPos.Y + math.max(4, liftH) + offY
	local p0 = from.Position
	local path = {
		rot = (targetCF and targetCF.Rotation) or targetRot or from.Rotation,
		p0 = p0,
		p1 = Vector3.new(p0.X, liftY, p0.Z),
		p2 = Vector3.new(p0.X, liftY, targetPos.Z),
		p3 = Vector3.new(targetPos.X, liftY, targetPos.Z),
		p4 = Vector3.new(targetPos.X, liftY, targetPos.Z),
	}
	local tRaise  = math.max(0.05, ls.moveRaiseTime or 1)
	local tEntry  = math.max(0.05, ls.moveRoadEntry or 1)
	local tTravel = math.max(0.05, ls.moveRoadTravel or 1.5)
	local tDrop   = math.max(0.05, ls.moveDropTime or 0.5)
	local sum = tRaise + tEntry + tTravel + tDrop
	local total = math.max(0.2, ls.moveDuration or sum)
	local k = total / sum
	local segs = {
		{ a = path.p0, b = path.p1, t = tRaise * k },
		{ a = path.p1, b = path.p2, t = tEntry * k },
		{ a = path.p2, b = path.p3, t = tTravel * k },
		{ a = path.p3, b = path.p4, t = tDrop * k },
	}
	for _, seg in ipairs(segs) do
		local t0 = os.clock()
		while true do
			if abortFn and abortFn() then return false end
			if not rk.Parent then return false end
			local a = math.clamp((os.clock() - t0) / seg.t, 0, 1)
			local e = a * a * (3 - 2 * a)
			pcall(function() rk:PivotTo(CFrame.new(seg.a:Lerp(seg.b, e)) * path.rot) end)
			if a >= 1 then break end
			RunService.Heartbeat:Wait()
		end
	end
	-- 收尾：优先用部署时保存的精确 pivot 位置（绝对准），旋转用目标朝向；否则回退 placeRocketOnTop。
	pcall(function() placeRocketOnTop(rk, targetPos, path.rot, cacheKey) end)
	-- 若部署时保存的精确 pivot 比当前落点更高（说明 placeRocketOnTop 对脏模型算偏了），改用它
	if exactPivot then
		local curP = rk:GetPivot().Position
		if exactPivot.Y > curP.Y + 0.5 then
			pcall(function() rk:PivotTo(CFrame.new(exactPivot) * path.rot) end)
		end
	end
	pcall(function() ensureRocketPrimary(rk) end)
	return true
end
-- v72：Pad 级搬运锁（声明在文件顶部，onBoarding 与搬运逻辑共用同一个表）。

-- ==================== v73：固定搬运路径（机库 ↔ 发射台同一条路线） ====================
-- 路径：起点垂直抬升 → 切向到「道路中心线（圆心→Pad 的半径线）」同半径点 →
--       沿半径移动到终点半径 → 切向到终点正上方 → 垂直落位。
-- 机库→发射台与发射台→机库共用同一组点，只是起终点互换，两个方向走同一条固定路线。
local function fixedMovePath(rk, padIdx, targetPos, targetRot)
	if not rk or not rk.Parent or not targetPos then return nil end
	local padTop = launchPadTopCenter(padIdx)
	if not padTop then return nil end
	local rPad = math.sqrt(padTop.X * padTop.X + padTop.Z * padTop.Z)
	if rPad < 1e-3 then return nil end
	local dirX, dirZ = padTop.X / rPad, padTop.Z / rPad
	local from = rk:GetPivot()
	local liftH = (Config.launchSite and Config.launchSite.moveLiftHeight) or 6
	local bbC, bbS = worldAABB(rk, "CameraAnchor")
	local offY, dx, dz = 0, 0, 0
	if bbS then
		offY = from.Position.Y - (bbC.Y - bbS.Y / 2)
		dx = from.Position.X - bbC.X
		dz = from.Position.Z - bbC.Z
	end
	local liftY = padTop.Y + math.max(4, liftH) + offY
	local rFrom = from.Position.X * dirX + from.Position.Z * dirZ
	local rTo = targetPos.X * dirX + targetPos.Z * dirZ
	return {
		rot = targetRot or from.Rotation,   -- v75：旋转基准 = 起点当前旋转，全程不变
		p0 = from.Position,
		p1 = Vector3.new(from.Position.X, liftY, from.Position.Z),
		p2 = Vector3.new(dirX * rFrom, liftY, dirZ * rFrom),
		p3 = Vector3.new(dirX * rTo, liftY, dirZ * rTo),
		p4 = Vector3.new(targetPos.X, liftY, targetPos.Z),
		p5 = Vector3.new(targetPos.X + dx, targetPos.Y + offY, targetPos.Z + dz),
	}
end

-- 沿固定路径播放搬运；instant=true 时直接落位（测试用，跳过过程）
local function animateMoveFixedTo(rk, padIdx, targetPos, targetRot, instant, cacheKey, exactPivot, abortFn)
	if not rk or not rk.Parent or not targetPos then return false end
	local path = fixedMovePath(rk, padIdx, targetPos, targetRot)
	if not path then return false end
	local rot = path.rot
	-- v75：全程纯平移——锚点旋转取起点当前值并保持不变，PivotTo 的旋转增量恒为单位，
	-- 机库↔发射台两个方向、以及升级后的重摆放都不会改变朝向。
	local function finish()
		pcall(function() rk:PivotTo(CFrame.new(path.p5) * rot) end)
		pcall(function() ensureRocketPrimary(rk) end)
		local _, pyaw, _ = rot:ToOrientation()
		pcall(function() rk:SetAttribute("PlaceYaw", pyaw) end)
		pcall(function() rk:SetAttribute("PlaceRot", rot) end)
	end
	if instant then
		finish()
		return true
	end
	local ls = Config.launchSite or {}
	local pts = { path.p0, path.p1, path.p2, path.p3, path.p4, path.p5 }
	local times = {
		math.max(0.05, ls.moveRaiseTime or 1),
		math.max(0.05, ls.moveRoadEntry or 1),
		math.max(0.05, ls.moveRoadTravel or 1.5),
		math.max(0.05, ls.moveRoadExit or 1),
		math.max(0.05, ls.moveDropTime or 0.5),
	}
	local segs = {}
	for i = 1, #times do
		local a, b = pts[i], pts[i + 1]
		if (b - a).Magnitude > 0.01 then
			segs[#segs + 1] = { a = a, b = b, t = times[i] }
		end
	end
	local sum = 0
	for _, s in ipairs(segs) do sum = sum + s.t end
	local total = math.max(0.2, ls.moveDuration or sum)
	local k = total / math.max(sum, 1e-6)
	for _, s in ipairs(segs) do
		local t0 = os.clock()
		local dur = s.t * k
		while true do
			if abortFn and abortFn() then return false end
			if not rk.Parent then return false end
			local a = math.clamp((os.clock() - t0) / dur, 0, 1)
			local e = a * a * (3 - 2 * a)
			pcall(function() rk:PivotTo(CFrame.new(s.a:Lerp(s.b, e)) * rot) end)
			if a >= 1 then break end
			RunService.Heartbeat:Wait()
		end
	end
	finish()
	return true
end

-- ==================== 搬运（机库 ↔ 发射台） ====================
-- 玩家交互机库火箭：发射台那枚先沿同一条固定路径回自己的机库槽位，再把这枚搬到发射台。
-- 搬运期间 Pad 锁 + 两枚火箭 state="Moving"，任何交互都会被 onBoarding 拒绝。
-- 测试开关 instantRocketOnPad 打开时直接落位（跳过过程，便于快速测试切换）。
startLaunchMove = function(player, padIdx, rocket)
	local profile = getProfile(player)
	if not profile then return false, "玩家数据异常" end
	if not rocket or not rocket.Parent then return false, "火箭不存在" end
	local targetTop = launchPadTopCenter(padIdx)
	if not targetTop then return false, "发射台不存在" end
	local st = rocketStates[rocket]
	if st and st.onPad then return false, "火箭已在发射台，直接交互登机即可" end
	if st and st.moving then return false, "该火箭正在搬运中" end
	if padMoveLock[padIdx] then return false, "发射台正在搬运中，请稍候" end
	padMoveLock[padIdx] = true

	-- 只找**本 Pad** 当前在发射台上的那枚（旧代码没按 padIdx 过滤，会误搬别的玩家的发射台火箭）
	local prevRocket, prevSt = nil, nil
	for rk2, st2 in pairs(rocketStates) do
		if rk2 ~= rocket and rk2 and rk2.Parent and st2 and not st2.background
			and st2.onPad and st2.padIdx == padIdx then
			prevRocket, prevSt = rk2, st2
		end
	end
	-- 搬运一开始就锁住两枚（onBoarding 靠 state ~= "Idle" 拒绝交互）
	if st then st.moving = true; st.state = "Moving" end
	if prevSt then prevSt.moving = true; prevSt.onPad = false; prevSt.state = "Moving" end

	local instant = Config.test and Config.test.instantRocketOnPad

	task.spawn(function()
		local okAll = pcall(function()
			-- 1) 发射台那枚先沿同一条固定路径回自己的固定槽位
			if prevRocket and prevRocket.Parent and prevSt then
				local hangarTop = prevRocket:GetAttribute("HomeTop") or prevSt.hangarTop
				if hangarTop then
					pcall(function()
						animateMoveFixedTo(
							prevRocket, padIdx, hangarTop, nil,
							instant, prevSt.hangarCacheKey,
							prevSt.hangarCF and prevSt.hangarCF.Position, nil)
					end)
				end
				prevSt.onPad = false
				prevSt.slot = prevSt.homeSlot
				prevSt.padIdx = padIdx
				prevSt.state = "Idle"
				prevSt.moving = nil
				prevSt.homePos = prevRocket:GetPivot().Position
				prevSt.homeCF = prevRocket:GetPivot()
				if not prevSt.hangarCF then prevSt.hangarCF = prevRocket:GetPivot() end
				pcall(function() prevRocket:SetAttribute("RocketSlot", prevSt.homeSlot) end)
				pcall(function() setRocketPromptEnabled(prevRocket, true) end)
			end
			-- 2) 交互这枚沿同一条固定路径去发射台（v74：不转向，保持库房朝向）
			local okM, moved = pcall(function()
				return animateMoveFixedTo(rocket, padIdx, targetTop, nil, instant, nil, nil, nil)
			end)
			if not okM then
				swarn("[RocketDiag][MOVE] 动画异常: " .. tostring(moved))
			elseif moved == false then
				swarn("[RocketDiag][MOVE] 动画中止（无路径/无父级）")
			end
			if not okM or moved == false then
				if st then st.moving = nil; st.state = "Idle" end
				return
			end
			-- 落位微调（水平对齐发射台中心）
			local bbC2, bbS2 = worldAABB(rocket, "CameraAnchor")
			if bbS2 then
				local dx, dz = bbC2.X - targetTop.X, bbC2.Z - targetTop.Z
				if math.abs(dx) > 0.001 or math.abs(dz) > 0.001 then
					rocket:PivotTo(rocket:GetPivot() * CFrame.new(-dx, 0, -dz))
				end
			end
			ensureRocketPrimary(rocket)
			local st2 = rocketStates[rocket]
			if st2 then
				st2.onPad = true
				st2.slot = nil
				st2.padIdx = padIdx
				st2.state = "Idle"
				st2.moving = nil
				st2.homePos = rocket:GetPivot().Position
				st2.homeCF = rocket:GetPivot()   -- 飞行结束回这里（发射台）
				pcall(function() rocket:SetAttribute("RocketSlot", nil) end)
				pcall(function() setRocketPromptEnabled(rocket, true) end)
			end
			-- v74：激活档位跟随新发射台火箭（商店升级数据跟随火箭）
			pcall(function()
				if M.syncActiveUpgrades and M.pushInit then
					local stNow = rocketStates[rocket]
					M.syncActiveUpgrades(profile, stNow and stNow.rocketId or rocket:GetAttribute("RocketId"))
					M.pushInit(player, profile)
				end
			end)
		end)
		padMoveLock[padIdx] = nil
		if st then
			st.moving = nil
			if st.state == "Moving" then st.state = "Idle" end
		end
		if prevSt then
			prevSt.moving = nil
			if prevSt.state == "Moving" then prevSt.state = "Idle" end
		end
		if not okAll then swarn("[RocketDiag] 搬运异常: " .. tostring(okAll)) end
	end)
	return true, nil
end
-- ==================== 玩家死亡处理（服务端权威复位） ====================
-- 飞行中死亡/跌落：清飞行状态、火箭归位、角色复活后复位到起飞点（就近重生，防高空坠落）
handlePlayerDeath = function(player)
	local profile = getProfile(player)
	if not profile then return end
	local rocket = profile.boardedRocket
	-- 飞行状态清理（Flight 模块注册的 endFlight 会在 NotifyEvent 收到死亡后统一收尾；
	-- 这里兜底清 boardedRocket 引用，防止死亡后 Deboard 逻辑再次复位）
	if profile.flying then
		profile.flying = false
	end
	profile.boardedRocket = nil
	if rocket then
		setRocketState(rocket, "Resetting")
		resetRocketToHome(rocket)
		setRocketPromptEnabled(rocket, true)
	end
	-- 复活复位：延迟到角色重生后，用起飞点/pad 重生点就近传送（见 teleportPlayerToDefault）
	local char = player.Character
	if char then
		task.delay(1.5, function()
			pcall(function()
				local ch = player.Character
				if ch and ch:FindFirstChild("HumanoidRootPart") then
					teleportPlayerToDefault(player, rocket)
				end
			end)
		end)
	end
end
ensureDeathHandler = function(player)
	if player:GetAttribute("RocketDeathBound") then return end
	player:SetAttribute("RocketDeathBound", true)
	player.CharacterAdded:Connect(function(char)
		pcall(function()
			-- 死亡后 Humanoid.Died 只触发一次；CharacterAdded 重启后由 ensureDeathHandler 重新绑定
			local hum = char:WaitForChild("Humanoid", 10)
			hum.Died:Connect(function()
				handlePlayerDeath(player)
				-- CharacterAutoLoads 已全局关闭，死亡后手动重生（复活后由传送逻辑就近复位）
				pcall(function()
					if player and player.Parent then
						-- v-next：1.5s 重生冷却。同一次死亡若因多个 Died 监听/状态机抖动被触发多次，
						-- 会连续 LoadCharacter → 角色反复回到出生点，看起来像"被传送回去"。
						local now = os.clock()
						local last = player:GetAttribute("RocketLastRespawn") or 0
						if now - last < 1.5 then
							return
						end
						player:SetAttribute("RocketLastRespawn", now)
						player:LoadCharacter()
					end
				end)
			end)
		end)
	end)
	local char = player.Character
	if char then
		local hum = char:FindFirstChildOfClass("Humanoid")
		if hum then
			hum.Died:Connect(function()
				handlePlayerDeath(player)
				-- CharacterAutoLoads 已全局关闭，死亡后手动重生
				pcall(function()
					if player and player.Parent then
						player:LoadCharacter()
					end
				end)
			end)
		end
	end
end
-- ==================== LaunchSite 信息牌：累计数据填充 ====================
-- v7.7：Bridge 下每段 Deck_<idx>.PlayerInfo 对应一位玩家（按加入顺序），从圆心侧视角
--   展示累计统计（服务端数据由 Server_Data 默认档 + Server_Flight 结算累加维护，跨重生不清零）。
--   玩家头像/名称不做处理（Avatar 位置场景已建好）。文本按候选名匹配，找不到只告警不阻塞。
-- v7.8：扩展存档类累计展示——游玩时长 / 累计燃料吨数 / 当前状态 / 表现推力与表现燃料（替代型号），
--   千分位用逗号；文本保持英文、专业性表达。
local playerInfoWarned = {}
-- 千分位逗号格式化（整数，支持负数与任意位数）
local function formatInt(v)
	v = math.floor(tonumber(v) or 0)
	local s = tostring(v)
	local neg = ""
	if s:sub(1, 1) == "-" then neg = "-"; s = s:sub(2) end
	local parts = {}
	while #s > 3 do
		table.insert(parts, 1, s:sub(-3))
		s = s:sub(1, -4)
	end
	table.insert(parts, 1, s)
	return neg .. table.concat(parts, ",")
end
-- 千分位逗号 + 固定小数位（dec=2 → "12,345.67"）
local function formatDec(v, dec)
	v = tonumber(v) or 0
	local neg = v < 0
	local av = math.abs(v)
	local mult = 10 ^ (dec or 0)
	local intPart = math.floor(av * mult + 0.5) / mult
	local intStr = tostring(math.floor(intPart + 1e-9))
	local frac = string.format("%." .. (dec or 0) .. "f", intPart - math.floor(intPart))
	return (neg and "-" or "") .. formatInt(intStr) .. frac:sub(2)
end
-- 游玩时长：秒 → H:MM:SS（跨小时不限位）
local function formatDuration(sec)
	sec = math.max(0, math.floor(tonumber(sec) or 0))
	local h = math.floor(sec / 3600)
	local m = math.floor((sec % 3600) / 60)
	local s = sec % 60
	return string.format("%d:%02d:%02d", h, m, s)
end
-- 当前状态：Lobby / Boarding / Flying（服务端权威：飞行中 → Flying；已登机未起飞 → Boarding）
local function statusFor(profile)
	if profile.flying then return "Flying" end
	if profile.boardedRocket then return "Boarding" end
	return "Lobby"
end
local PLAYER_INFO_TEXT = {
	{ key = "status",      names = { "Status", "StatusLabel", "State", "StateLabel", "PlayerStatus" }, fmt = function(profile) return "Status: " .. statusFor(profile) end },
	{ key = "totalFlights", names = { "TotalFlights", "Flights", "FlightsLabel", "FlightLabel", "LaunchCount" }, fmt = function(profile) return "Flights: " .. formatInt(profile.totalFlights) end },
	{ key = "totalHeight",  names = { "TotalHeight", "TotalDistance", "Distance", "Height", "TotalHeightLabel", "DistLabel" }, fmt = function(profile) return "Distance: " .. formatDec(profile.totalHeight, 2) .. " km" end },
	{ key = "totalCoins",   names = { "TotalCoins", "TotalEarned", "Earned", "EarnedLabel", "CoinsLabel", "MoneyTotal" }, fmt = function(profile) return "Earned: $" .. formatMoneyUnit(profile.totalCoins, 2) end },
	{ key = "rebirths",     names = { "Rebirths", "RebirthLabel", "RB" }, fmt = function(profile) return "Rebirths: " .. formatInt(profile.rebirths) end },
	{ key = "bestHeight",   names = { "BestHeight", "Best", "BestLabel", "Record" }, fmt = function(profile) return "Best: " .. formatDec(profile.bestHeight, 2) .. " km" end },
	-- v7.8：新增展示项——游玩时长 / 累计燃料吨数 / 表现推力 / 表现燃料（原"火箭阶段"型号位改为表现数值）
	{ key = "playtime",     names = { "Playtime", "PlayTime", "Time", "TimeLabel", "PlaytimeLabel" }, fmt = function(profile) local live = (profile.playtime or 0) + math.max(0, os.clock() - (profile.joinTime or os.clock())) return "Playtime: " .. formatDuration(live) end },
	{ key = "fuelUsed",     names = { "FuelUsed", "FuelUsedLabel", "TotalFuel", "FuelTotal", "FuelUsedTotal" }, fmt = function(profile) return "Fuel Used: " .. formatDec(profile.totalFuelUsed, 2) .. " t" end },
	{ key = "thrust",       names = { "Thrust", "ThrustLabel", "ThrustValue" }, fmt = function(profile) return "Thrust: " .. formatInt((M.thrustAt and M.thrustAt(profile.rocketId) or 0) * 1e6) .. " N" end },
	{ key = "fuelTime",     names = { "FuelTime", "Fuel", "FuelLabel", "FuelTimeLabel" }, fmt = function(profile) local secs = M.fuelTimeAt and M.fuelTimeAt(profile.fuelId) or 0 local tons = secs * (Config.fuelBurnRateKgPerSec or 0) / 1000 return "Fuel: " .. formatInt(tons) .. " t" end },
}
local function setInfoText(info, profile, item)
	for _, n in ipairs(item.names) do
		local label = info:FindFirstChild(n)
		if label and label:IsA("TextLabel") then
			label.Text = item.fmt(profile)
			return
		end
	end
	local warnKey = tostring(info:GetFullName()) .. "|" .. item.key
	if not playerInfoWarned[warnKey] then
		playerInfoWarned[warnKey] = true
		swarn(string.format("[RocketIncremental] 信息牌 %s 缺少文本（可选名：%s）", info:GetFullName(), table.concat(item.names, " / ")))
	end
end
-- 全局：Server_Flight 结算后 / PlayerAdded / PlayerRemoving 调用
refreshPlayerInfo = function()
	pcall(function()
		if not launchSiteEnabled() then return end
		local root = workspace:FindFirstChild(Config.launchSite.folderName or "LaunchSite")
		if not root then return end
		local bridge = root:FindFirstChild("Bridge")
		if not bridge then return end
		-- ===== 区域 → 玩家：按 profile.launchPad 对位 =====
		-- 玩家被随机分到哪个 Pad，他的信息就写在那个区域：Deck_N（头像+名字）与 AirWall_N（统计面板）。
		-- Deck_N / AirWall_N / Pad_N 是同一个 45° 方位（见 console_generate_launch），
		-- 所以绝对不能按进服顺序填——那样玩家分到 Pad_5 却显示在 Deck_1 上。
		local byPad = {}
		for _, plr in ipairs(Players:GetPlayers()) do
			local profile = getProfile(plr)
			local padIdx = profile and profile.launchPad
			if padIdx and padIdx >= 1 then
				byPad[padIdx] = plr
			end
		end
		local function padIndexOf(name, prefix)
			return tonumber(name:match("^" .. prefix .. "_(%d+)$"))
		end
		for _, node in ipairs(bridge:GetChildren()) do
			-- ① AirWall_N：统计面板
			local wallIdx = padIndexOf(node.Name, "AirWall")
			if wallIdx then
				local info = node:FindFirstChild("PlayerInfo")
				if info then
					local plr = byPad[wallIdx]
					local profile = plr and getProfile(plr)
					for _, item in ipairs(PLAYER_INFO_TEXT) do
						if profile then
							setInfoText(info, profile, item)
						else
							-- 该区域没有玩家：清回占位符，避免残留上一个人的数据
							for _, n in ipairs(item.names) do
								local label = info:FindFirstChild(n)
								if label and label:IsA("TextLabel") then
									label.Text = ""
									break
								end
							end
						end
					end
				end
			end
			-- ② Deck_N：头像 + 名字
			local deckIdx = padIndexOf(node.Name, "Deck")
			if deckIdx then
				local info = node:FindFirstChild("PlayerInfo")
				if info then
					local av = info:FindFirstChild("Avatar")
					local nm = info:FindFirstChild("NameLabel")
					local plr = byPad[deckIdx]
					if plr then
						if av then
							pcall(function()
								av.Image = string.format("rbxthumb://type=AvatarHeadShot&id=%d&w=150&h=150", plr.UserId)
							end)
						end
						if nm then nm.Text = plr.Name end
					else
						if av then pcall(function() av.Image = "" end) end
						if nm then nm.Text = "" end
					end
				end
			end
		end
	end)
end
M.refreshPlayerInfo = refreshPlayerInfo
-- ==================== 桥面 Deck / AirWall 玩家信息（按区域对位） ====================
-- 统一由 refreshPlayerInfo 负责写入（Deck_N 头像+名字、AirWall_N 统计），
-- 这里只保留「玩家进出时触发一次刷新」的入口：
--   · 原来那份独立脚本按进服顺序占 Deck，玩家被随机分到 Pad_5 却显示在 Deck_1 上（错位）
--   · 现在一律按 profile.launchPad 对位，空区域回落空白
local deckOrder = {}
local function renderDeckSlots()
	pcall(refreshPlayerInfo)
end
local function addDeckPlayer(player)
	for _, existing in ipairs(deckOrder) do
		if existing == player then
			renderDeckSlots()
			return
		end
	end
	table.insert(deckOrder, player)
	renderDeckSlots()
	-- Pad 分配比这里稍晚（spawnHallRocketsFor 里有克隆/放置耗时），补刷一次
	task.delay(1, function() pcall(renderDeckSlots) end)
	task.delay(3, function() pcall(renderDeckSlots) end)
end
local function removeDeckPlayer(player)
	for i = #deckOrder, 1, -1 do
		if deckOrder[i] == player then
			table.remove(deckOrder, i)
		end
	end
	renderDeckSlots()
end
-- ==================== 场景内统计 UI 描边 ====================
-- LaunchSite 里的统计面板（Bridge/Deck_* 的 NameLabel、AirWall 的 PlayerInfo 统计行等）
-- 都是 SurfaceGui 里的 TextLabel，生成场景时没加描边，远处看字会糊。这里在运行时统一补齐：
--   幂等——已经有 UIStroke 的跳过，脚本重载/重新生成场景都不会重复叠加。
-- 画布很大（≈50px/stud），描边按像素算，所以厚度要给到 8 左右才看得出来。
local SCENE_STROKE_THICKNESS = 8
ensureSurfaceUiStroke = function()
	local root = workspace:FindFirstChild((Config.launchSite and Config.launchSite.folderName) or "LaunchSite")
	if not root then return end
	for _, gui in ipairs(root:GetDescendants()) do
		if gui:IsA("SurfaceGui") then
			for _, lbl in ipairs(gui:GetDescendants()) do
				if lbl:IsA("TextLabel") and not lbl:FindFirstChildOfClass("UIStroke") then
					local stroke = Instance.new("UIStroke")
					stroke.Name = "Outline"
					stroke.Color = Color3.fromRGB(0, 0, 0)
					stroke.Thickness = SCENE_STROKE_THICKNESS
					stroke.Transparency = 0.1
					stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Contextual
					stroke.Parent = lbl
				end
			end
		end
	end
end
-- ==================== PlayerAdded / PlayerRemoving 装配 ====================
local function onPlayerAdded(player)
	local ok, err = pcall(function()
		-- 数据初始化（Server_Data 提供 getProfile，登录时自动建档/加载）
		local profile = getProfile(player)
		diagWarn(string.format("[RocketDiag] onPlayerAdded 入口：player=%s profile=%s launchSiteEnabled=%s", tostring(player and player.Name), tostring(profile ~= nil), tostring(launchSiteEnabled())))
		if launchSiteEnabled() then
			-- LaunchSite 模式：StarterPlayer.CharacterAutoLoads 已在模块装配时全局关闭
			-- 优化项 3：先 LoadCharacter 再部署——角色资源流送与机库/发射台部署并行执行；
			-- 背景火箭填充已在 ensureLaunchSiteSpawn 内 task.spawn 后台执行，LoadCharacter 不被同步部署阻塞；
			-- 部署完成后由 ensureLaunchSiteSpawn 绑定的 CharacterAdded 传送逻辑把角色拉到 Pad 重生点
			if not player.Character then
				local okLoad, errLoad = pcall(function()
					player:LoadCharacter()
				end)
				if not okLoad then
					diagWarn("[RocketDiag] LoadCharacter 失败：" .. tostring(errLoad))
				end
			end
			spawnHallRocketsFor(player)          -- 机库/发射台部署（instant 快捷或机库循环；首枚搬运已异步）
			ensureLaunchSiteSpawn(player)        -- 绑定出生/重生传送 + 背景火箭（后台协程）
			ensureDeathHandler(player)
			-- 兜底：8 秒仍未生成角色则强制手动加载，防止脚本异常导致玩家无角色
			task.delay(8, function()
				if player and player.Parent and not player.Character then
					pcall(function()
						player:LoadCharacter()
					end)
				end
			end)
		else
			-- 纯大厅模式：同样需要手动生成角色（CharacterAutoLoads 已全局关闭）
			ensureLaunchSiteSpawn(player)
			ensureDeathHandler(player)
			if not player.Character then
				pcall(function()
					player:LoadCharacter()
				end)
			end
		end
		-- 通知客户端进入
		NotifyEvent:FireClient(player, { type = "enter", rocket = nil })
		-- v7.7：玩家加入后刷新信息牌（段位按加入顺序）
		refreshPlayerInfo()
		-- 桥面 Deck 头像/名字（按进服顺序占位）
		addDeckPlayer(player)
		-- v10：进服异步读 DataStore 老档合并（拆分后装配处补回 loadProfileFromDataStore，
		--      否则 DataStore 存档从不被读取，进服永远默认档）
		loadProfileFromDataStore(player)
	end)
	if not ok then
		diagWarn("[RocketDiag] onPlayerAdded 异常（被 pcall 捕获）：" .. tostring(err))
	end
end
local function onPlayerRemoving(player)
	pcall(function()
		local profile = getProfile(player)
		if not profile then return end
		-- v9：飞行中退出先结算应得收益（飞行中未实时入账，防止中途退出丢收益）
		if profile.flying and profile.flying.creditedMoney and profile.flying.creditedMoney > 0 then
			profile.money += profile.flying.creditedMoney
		end
		-- 清理登机/飞行状态
		profile.flying = false
		local rocket = profile.boardedRocket
		profile.boardedRocket = nil
		if rocket then
			setRocketState(rocket, "Resetting")
			resetRocketToHome(rocket)
			setRocketPromptEnabled(rocket, true)
		end
		-- 清理 LaunchSite 部署（发射台基座与背景火箭；机库内火箭随 Area 一起回收）
		removeLaunchPadsFor()
		-- v7.7：玩家离开后刷新信息牌（后续玩家段位顺移）
		refreshPlayerInfo()
		-- 桥面 Deck 头像/名字重排（离开的人腾出槽位）
		removeDeckPlayer(player)
		-- v10：存档保存（拆分后装配处统一负责：写内存 saves + DataStore；
		--      原注释"由 Server_Data 的 PlayerRemoving 钩子负责"并不存在，已在此补回）
		saves[player.UserId] = profile
		saveProfileToDataStore(player, profile)
		profiles[player] = nil
		-- v-next：该玩家腾出的 Pad 要重新补上背景火箭（removeLaunchPadsFor 刚把全部背景清掉了），
		-- 否则空 Pad 上没有火箭，无玩家区域的自动发射就无火箭可用。等 profiles 清完再补。
		task.delay(0.5, function()
			pcall(fillBackgroundRockets)
		end)
	end)
end
Players.PlayerAdded:Connect(onPlayerAdded)
Players.PlayerRemoving:Connect(onPlayerRemoving)
for _, player in ipairs(Players:GetPlayers()) do
	task.spawn(onPlayerAdded, player)
end
-- v7.7：初始装配完成后补刷一次信息牌（覆盖脚本重载时在线玩家补发）
task.spawn(refreshPlayerInfo)
-- 桥面 Deck 头像/名字：脚本重载时把已在线的玩家补上（onPlayerAdded 里也会加，这里防重）
task.spawn(function()
	task.wait(1)
	pcall(renderDeckSlots)
end)
-- 场景统计 UI 描边：等场景/UI 装配完再补一次
task.spawn(function()
	task.wait(1)
	pcall(ensureSurfaceUiStroke)
end)
-- v7.8：信息牌定时刷新（playtime 实时累计 / 状态切换等事件刷新覆盖不到的周期场景，每 5 秒一次）
task.spawn(function()
	while true do
		task.wait(5)
		pcall(function() if M.refreshPlayerInfo then M.refreshPlayerInfo() end end)
	end
end)
-- ==================== 模块导出注册（跨模块共享） ====================
M.hideCharacter = hideCharacter
M.restoreCharacter = restoreCharacter
M.setRocketPromptEnabled = setRocketPromptEnabled
M.setRocketState = setRocketState
M.resetRocketToHome = resetRocketToHome
M.findSeat = findSeat
M.setSeatInteractable = setSeatInteractable
M.teleportPlayerToDefault = teleportPlayerToDefault
M.refreshHallRockets = spawnHallRocketsFor
_G.RocketRefreshHall = spawnHallRocketsFor
M.launchPads = launchPads
M.launchSiteEnabled = launchSiteEnabled
M.launchPadTopCenter = launchPadTopCenter
M.respawnPos = respawnPos
M.startLaunchMove = startLaunchMove
M.launchMovePath = launchMovePath          -- 搬运路径关键点（机库→道路中心线→发射台），Ambient 复用
M.animateMoveToPad = animateMoveToPad      -- 搬运逐帧动画（玩家/机器人共用同一份）
M.ensurePrompt = ensurePrompt
M.findChildCI = findChildCI
M.templateForRocketId = templateForRocketId
M.ensureRocketPrimary = ensureRocketPrimary
M.placeRocketOnTop = placeRocketOnTop
M.visualScaleForProfile = visualScaleForProfile
M.scaleRocketVisual = scaleRocketVisual
M.sortedOwnedRocketIds = sortedOwnedRocketIds
M.spawnHallRocketsFor = spawnHallRocketsFor
M.removeHallRocketsFor = removeLaunchPadsFor
M.ensureLaunchPadForPlayer = ensureLaunchPadForPlayer
M.ensureLaunchSiteSpawn = ensureLaunchSiteSpawn
M.removeLaunchPadsFor = removeLaunchPadsFor
M.handlePlayerDeath = handlePlayerDeath
M.ensureDeathHandler = ensureDeathHandler
M.renderDeckSlots = renderDeckSlots              -- 桥面 Deck 头像/名字重排
M.ensureSurfaceUiStroke = ensureSurfaceUiStroke  -- 场景统计 UI 描边（幂等）
-- 补充：核心状态表导出
M.rocketOwners = rocketOwners
M.rocketStates = rocketStates
return M