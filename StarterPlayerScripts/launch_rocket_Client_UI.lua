local DEBUG_UI = false
local _rawPrint, _rawWarn = print, warn
local function uprint(...) if DEBUG_UI then _rawPrint(...) end end
local function uwarn(...) if DEBUG_UI then _rawWarn(...) end end
-- ============================================================
-- launch_rocket_Client_UI.lua  （ModuleScript）  [拆分自 launch_rocket_Client.lua]
-- 功能模块：界面（客户端）
--   UI 根查找 / 控件多别名绑定 / 状态容器切换（lobby/boarding/flying）/
--   常驻控件（金币/等级/经验条/高度条/玩家头像）/ 飞行 HUD 控件 /
--   撞击扣速显示（SpeedLossLabel）/ 燃料倒计时 / 登机·长按蓄力·松手起飞·取消 /
--   飞行中脱离 / 大厅商店·重生·AUTO 自动飞行 / 常驻 UI 更新 /
--   服务端广播处理（NotifyEvent 全类型）/ init 重试
-- 放置：StarterPlayer > StarterPlayerScripts（与 Client_Flight.lua、Client_Main.lua 同目录）
-- 装配：入口 LocalScript（Client_Main.lua）先 require 本模块，再 require Client_Flight.lua
-- 依赖：require Client_Flight 把 startCameraFollow/stopCameraFollow/destroyVisualProxy
--       注册到本模块导出的 M 总线；本模块事件回调经 M 延迟调用（事件触发晚于装配，安全）
-- 跨模块共享（本模块导出 M）：find/findAny/flying/flyingState/followRocket/_zoomCfg/zoomCfg/root/setState
-- ============================================================

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local TweenService = game:GetService("TweenService")
local player = Players.LocalPlayer
local pg = player:WaitForChild("PlayerGui")

-- v7.4：相机缩放范围由 Config.cameraZoom 控制——服务端在登机通知（boarding）时下发四值，
-- 客户端存到 _zoomCfg 后经 zoomCfg 读取。禁止 require ServerScriptService 下的 Config：
-- 该容器内容不复制到客户端，WaitForChild 会无限挂起（Infinite yield）阻塞整个脚本导致无法登机。
local _zoomCfg = nil
local curScaleStudsPerKm = 100   -- 由 flying_start 广播的 scaleStudsPerKm 更新（studs↔m 兜底换算用，勿写死）
local function zoomCfg(name, def)
	if _zoomCfg and type(_zoomCfg[name]) == "number" then
		return _zoomCfg[name]
	end
	return def
end

local LaunchEvent = ReplicatedStorage:WaitForChild("LaunchEvent")
local BuyEvent    = ReplicatedStorage:WaitForChild("BuyEvent")
local MoveEvent   = ReplicatedStorage:WaitForChild("MoveEvent")
local StopEvent   = ReplicatedStorage:WaitForChild("StopEvent")
local DeboardEvent = ReplicatedStorage:WaitForChild("DeboardEvent")
local NotifyEvent = ReplicatedStorage:WaitForChild("NotifyEvent")
-- AUTO 自动登机事件（Server_Data 创建；服务端未更新时 nil，AUTO 回退为等手动登机）
local AutoBoardEvent = ReplicatedStorage:FindFirstChild("AutoBoardEvent")
if not AutoBoardEvent then
	AutoBoardEvent = ReplicatedStorage:WaitForChild("AutoBoardEvent", 10)
end
if not AutoBoardEvent then
	uwarn("[RocketIncremental] AutoBoardEvent not found (server not updated), AUTO will wait for manual boarding")
end

-- ---------- UI 根（容错 Folder/ScreenGui；根名非 UI/ScreenGui 时兜底取任意 ScreenGui，避免脚本失效导致 UI 停留初始不透明状态） ----------
local UI = pg:WaitForChild("UI", 10)
if not UI then UI = pg:WaitForChild("ScreenGui", 10) end
if not UI then
	UI = pg:FindFirstChildOfClass("ScreenGui")
end
if not UI then return {} end
local root = UI:IsA("Folder") and (UI:FindFirstChildOfClass("ScreenGui") or UI) or UI

-- v42：低端机/首次加载时 ScreenGui 可能先到、子级后到（实测 PlayerGui 已有 UI，但 LobbyFrame/FlyingFrame
-- 还没复制进来），下面所有 find 都会拿到 nil → 整个 UI 永久失效（控制台一串“未找到xxx”）。
-- 这里先等关键容器到位（最多 10s）再绑定。
if root then
	local _deadline = os.clock() + 10
	while os.clock() < _deadline
		and not root:FindFirstChild("LobbyFrame")
		and not root:FindFirstChild("FlyingFrame")
		and not root:FindFirstChild("BoardingFrame") do
		task.wait(0.1)
	end
end

-- ---------- 容错查找 ----------
local function find(container, name, class)
	if not container then return nil end
	local obj = container:FindFirstChild(name)
	if obj and (not class or obj:IsA(class)) then return obj end
	-- 直接子级未命中：递归按 名+类 查找第一个（控件可能被嵌套，如误拖进 AUTO Folder）
	for _, child in ipairs(container:GetDescendants()) do
		if child.Name == name and (not class or child:IsA(class)) then
			return child
		end
	end
	return nil
end

-- ---------- 多别名兜底查找（UI 控件命名不一致时仍能命中） ----------
local function findAny(container, names, class)
	if not container then return nil end
	for _, n in ipairs(names) do
		local obj = find(container, n, class)
		if obj then return obj end
	end
	return nil
end

-- ---------- 文本写入（v5.5：定义提前，修复 refreshSubSpeed 在 setText 声明前调用报 nil 中断、SubSpeed 永不更新的问题） ----------
local function setText(lbl, txt)
	if lbl and (lbl:IsA("TextLabel") or lbl:IsA("TextButton")) then
		lbl.Text = txt
	end
end

-- ---------- 千分位格式化（v9.31：所有带数字的 UI 文本统一千分位，逗号分隔） ----------
-- 整数千分位：formatInt(1234567) → "1,234,567"（支持负数与任意位数）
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
-- 千分位 + 固定小数位：formatDec(12345.678, 2) → "12,345.68"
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
-- 货币/经验单位：>=1000 按 K/M/B 缩写（1K=1e3、1M=1e6、1B=1e9），小于 1000 按 dec 位小数
local function formatUnit(v, dec)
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
		s = formatDec(av, dec or 0)
	elseif dec then
		s = string.format("%." .. tostring(dec) .. "f", scaled)
	else
		s = (string.format("%.1f", scaled):gsub("%.0$", ""))
	end
	return (neg and "-" or "") .. s .. suffix
end

-- ---------- 状态切换（v3 修复：三个状态容器多别名兜底，命名不一致仍能切 Visible；缺失时 warn 提示控件名） ----------
local lobby   = findAny(root, {"LobbyFrame", "Lobby", "大厅"})
local boarding = findAny(root, {"BoardingFrame", "Boarding", "BoardFrame", "登机Frame"})
local flying  = findAny(root, {"FlyingFrame", "FlightFrame", "Flying", "飞行", "FlyFrame", "FlyingUI", "FlightUI", "飞行UI", "飞行界面", "RocketHUD"})
if not lobby then uwarn("[RocketIncremental] 未找到大厅状态容器（候选：LobbyFrame/Lobby/大厅），UI 状态切换可能失效") end
if not boarding then uwarn("[RocketIncremental] 未找到登机状态容器（候选：BoardingFrame/Boarding/BoardFrame/登机Frame），UI 状态切换可能失效") end
if not flying then uwarn("[RocketIncremental] 未找到飞行状态容器（候选：FlyingFrame/FlightFrame/Flying/飞行/FlyFrame/FlyingUI/FlightUI/飞行UI/飞行界面/RocketHUD），UI 状态切换可能失效") end

-- 修复：三个全屏状态容器帧统一透明背景，防止不透明 Frame 糊住整个屏幕遮挡 3D；保留子控件原有样式
local function makeStateBgTransparent(fr)
	if fr and (fr:IsA("Frame") or fr:IsA("ImageLabel")) then
		fr.BackgroundTransparency = 1
	end
end
makeStateBgTransparent(lobby)
makeStateBgTransparent(boarding)
makeStateBgTransparent(flying)

-- v9.4：移动端隐藏默认 TouchControls（虚拟摇杆/跳跃按钮）——登机/飞行中隐藏，回大厅/脱离恢复
local GuiService = game:GetService("GuiService")
local rocketState = nil   -- RocketState 控制器初始化后赋值（setState 控制显示/隐藏）
local function setState(s)
	-- 诊断：点火倒计时期间如果登机面板被切走，打一行日志便于定位（不影响流程）
	if s ~= "boarding" and pg then
		local igniting = false
		pcall(function() igniting = (pg:GetAttribute("RocketIgniting") == true) end)
		if igniting then
			uwarn("[RocketIncremental] 点火倒计时期间登机界面被切到 " .. tostring(s) .. "（倒计时会看不见）")
		end
	end
	if lobby then lobby.Visible = (s == "lobby") end
	if boarding then boarding.Visible = (s == "boarding") end
	if flying then flying.Visible = (s == "flying") end
	if rocketState then rocketState.Visible = (s == "flying") end
	GuiService.TouchControlsEnabled = (s ~= "boarding" and s ~= "flying")
end
setState("lobby")

-- ==================== 跨模块共享总线（本模块导出，Client_Flight 注册相机/视觉代理函数） ====================
local M = {}
M.find = find
M.findAny = findAny
M.setText = setText
M.root = root
M.lobby = lobby
M.boarding = boarding
M.flying = flying
M.setState = setState
M.flyingState = false            -- 飞行中标志（UI 广播维护；Flight 视觉代理/相机读取）
M.followRocket = nil             -- 登机时保存的火箭实例（UI boarding 广播写入；Flight 相机读取）
M._zoomCfg = nil
M.zoomCfg = function(name, def)
	if M._zoomCfg and type(M._zoomCfg[name]) == "number" then
		return M._zoomCfg[name]
	end
	return def
end
M.LaunchEvent = LaunchEvent
M.BuyEvent = BuyEvent
M.MoveEvent = MoveEvent
M.playClick = nil   -- 由 Audio 模块装配时注入（见 Audio require）
M.StopEvent = StopEvent
M.DeboardEvent = DeboardEvent
M.NotifyEvent = NotifyEvent

-- ==================== RocketState：当前阶段的撞击次数 ====================
-- 只在飞行显示；整枚火箭所有阶段的可撞次数一次性展示。
-- 方块颜色按阶段取；撞击从左到右变灰；分离只进位，不删除已显示方块。
rocketState = findAny(root, {"RocketState"}, "Frame")
local rsFrameTpl = nil
local rsFrames, rsFrameStage, rsUsed = {}, {}, {}
local rsHp, rsStage, rsStages = {}, 1, 0
local rsColors = {}
local RS_PALETTE = {
	Color3.fromRGB(65, 252, 255),
	Color3.fromRGB(110, 255, 150),
	Color3.fromRGB(255, 195, 70),
	Color3.fromRGB(200, 140, 255),
}
local RS_GREY = Color3.fromRGB(191, 191, 191)

if rocketState then
	rocketState.Visible = false
	local f1 = rocketState:FindFirstChild("1")
	local f3 = rocketState:FindFirstChild("3")
	if f1 then
		RS_PALETTE[1] = f1.BackgroundColor3
		rsFrameTpl = f1:Clone()
		rsFrameTpl.Name = "__tpl"
		rsFrameTpl.Visible = false
	end
	if f3 then RS_GREY = f3.BackgroundColor3 end
	for i = 1, 3 do
		local f = rocketState:FindFirstChild(tostring(i))
		if f then f:Destroy() end
	end
	if rsFrameTpl then rsFrameTpl.Parent = rocketState end
end

local function rsClearFrames()
	for _, f in ipairs(rsFrames) do
		if f and f.Parent then f:Destroy() end
	end
	rsFrames = {}
	rsFrameStage = {}
	rsUsed = {}
end

-- 整枚火箭所有阶段一次性铺开：每级按可撞次数放方块，最后一级 1 个；全等宽。
local function rsRenderAll()
	rsClearFrames()
	if not rocketState or not rsFrameTpl or rsStages < 1 then return end
	local nSmall = 0
	for st = 1, rsStages - 1 do nSmall = nSmall + rsHp[st] end
	local gap = 0.04
	local total = nSmall + 1
	local w = (1 - (total - 1) * gap) / total
	local idx = 1
	for st = 1, rsStages - 1 do
		local color = rsColors[st] or RS_PALETTE[1]
		for _ = 1, rsHp[st] do
			local f = rsFrameTpl:Clone()
			f.Name = "Hit" .. idx
			f.Visible = true
			f.BackgroundColor3 = color
			f.Position = UDim2.new((idx - 1) * (w + gap), 0, 0, 0)
			f.Size = UDim2.new(w, 0, 1, 0)
			f.Parent = rocketState
			rsFrames[idx] = f
			rsFrameStage[idx] = st
			rsUsed[idx] = false
			idx = idx + 1
		end
	end
	local bar = rsFrameTpl:Clone()
	bar.Name = "FinalBar"
	bar.Visible = true
	bar.BackgroundColor3 = rsColors[rsStages] or RS_PALETTE[1]
	bar.Position = UDim2.new(nSmall * (w + gap), 0, 0, 0)
	bar.Size = UDim2.new(w, 0, 1, 0)
	bar.Parent = rocketState
	rsFrames[idx] = bar
	rsFrameStage[idx] = rsStages
	rsStage = 1
end

local function rsBuild(rocket)
	rsStages = 0
	rsStage = 1
	if not rocket then rsClearFrames() return end
	local stageNums = {}
	for _, c in ipairs(rocket:GetChildren()) do
		local n = tonumber(c.Name:match("^Stage(%d+)$"))
		if n then stageNums[#stageNums + 1] = n end
	end
	table.sort(stageNums)
	rsStages = #stageNums
	local baseHp = (rsStages >= 3) and {4, 3, 2} or {3, 3}   -- 与服务端 stageMaxHitsByModel 对齐（SLS 4/3/2，STS 3/3）
	rsHp = {}
	rsColors = {}
	for i = 1, rsStages do
		rsHp[i] = baseHp[i] or 2
		rsColors[i] = RS_PALETTE[((i - 1) % #RS_PALETTE) + 1]
	end
	rsRenderAll()
end

local function rsOnHit()
	if rsStages < 1 or rsStage >= rsStages then return end
	for i = 1, #rsFrames do
		if rsFrameStage[i] == rsStage and rsFrames[i] and not rsUsed[i] then
			rsUsed[i] = true
			rsFrames[i].BackgroundColor3 = RS_GREY
			return
		end
	end
end

local function rsOnDetach(rocket)
	if not rocket or rocket ~= M.followRocket then return end
	if rsStage < rsStages then
		rsStage = rsStage + 1   -- 只进位，不重建：所有阶段的方块常驻
	end
end

local rsRVE = ReplicatedStorage:FindFirstChild("RocketVisualEvent")
if rsRVE then
	rsRVE.OnClientEvent:Connect(function(data)
		if data and data.kind == "stage_detach" then rsOnDetach(data.rocket) end
	end)
else
	task.spawn(function()
		local r = ReplicatedStorage:WaitForChild("RocketVisualEvent", 10)
		if r then
			r.OnClientEvent:Connect(function(data)
				if data and data.kind == "stage_detach" then rsOnDetach(data.rocket) end
			end)
		end
	end)
end

-- ==================== 通用按钮按压反馈（按下缩小 0.92、松开恢复 1.0） ====================
-- v9.3：纯渲染缩放（UIScale），不修改 Size/Position——
-- ① 不受按钮 AnchorPoint 影响（UIScale.Pivot 相对对象自身，(0.5,0.5) 即几何中心）；
-- ② 不受自动布局（UIListLayout 等）覆盖 Position 的影响（根本不改 Position）；
-- ③ 不与其他脚本对按钮 Position/Size 的持续控制冲突（飞行 LeftButton/RightButton 按住移动等）。
-- 每次按压都强制设置 Pivot 中心（修复旧版"UIScale 已存在时跳过 Pivot 设置导致左上角缩放"）。
-- 不干扰既有 MouseButton1Click / 长按蓄力 / 按住持续移动 / AUTO 开关等逻辑；
-- 鼠标与触摸通用（MouseButton1Down 覆盖触摸按下，InputEnded 兜底滑出松开恢复）。
local _pressTweens = {}
-- v9.6 确认版：恢复到用户认可的原始方案——UIScale + PivotOffset 中心缩放
-- （纯渲染缩放，不修改 Size / Position / AnchorPoint，无任何位置补偿逻辑）
local function tweenPressScale(btn, target)
	if not btn then return end
	local uis = btn:FindFirstChildOfClass("UIScale")
	if not uis then
		uis = Instance.new("UIScale")
		uis.Name = "PressScale"
		uis.Parent = btn
	end
	-- 中心锚点 PivotOffset=(0.5,0.5)，每次按压强制设置（防历史残留 UIScale 缺锚点退化为左上角缩放）
	pcall(function() btn.PivotOffset = Vector2.new(0.5, 0.5) end)
	local old = _pressTweens[btn]
	if old then old:Cancel() end
	local tw = TweenService:Create(uis, TweenInfo.new(0.08, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), { Scale = target })
	_pressTweens[btn] = tw
	tw:Play()
end
-- 统一挂载入口：仅为 TextButton/ImageButton 挂载；TextLabel（如 CountdownLabel）自动跳过
local function installPressFeedback(btn)
	if not btn then return end
	if not (btn:IsA("TextButton") or btn:IsA("ImageButton")) then return end
	if btn:FindFirstChild("PressFeedback") then return end   -- 防重复挂载
	local tag = Instance.new("ObjectValue")
	tag.Name = "PressFeedback"
	tag.Parent = btn
	btn.MouseButton1Down:Connect(function()
		tweenPressScale(btn, 0.92)
		if not btn:GetAttribute("NoClickSfx") and M.playClick then M.playClick() end
	end)
	btn.MouseButton1Up:Connect(function() tweenPressScale(btn, 1.0) end)
	btn.MouseLeave:Connect(function() tweenPressScale(btn, 1.0) end)
	btn.InputEnded:Connect(function(input, gpe)
		if gpe then return end
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			tweenPressScale(btn, 1.0)
		end
	end)
end

-- 常驻控件（多别名兜底：findAny 定义见上方状态切换区）
-- 修改稿（六、UI设计）：MoneyLabel 从 UI 根级常驻移入 LobbyFrame（发射场状态容器）下；先查 lobby，根级兜底兼容旧 UI
local moneyLabel = findAny(lobby, {"MoneyLabel", "Money", "CoinLabel", "GoldLabel", "金币"}, "TextLabel")
	or findAny(lobby, {"MoneyLabel", "Money", "CoinLabel", "GoldLabel", "金币"})
	or findAny(root, {"MoneyLabel", "Money", "CoinLabel", "GoldLabel", "金币"}, "TextLabel")
	or findAny(root, {"MoneyLabel", "Money", "CoinLabel", "GoldLabel", "金币"})
-- 修改稿：UI 根级新增 StarterPack（新手包，用途待确认，先做占位绑定）
local starterPack = find(root, "StarterPack", "Frame") or findAny(root, {"StarterPack", "StartPack", "新手包"}, "Frame")
if starterPack then
	-- v28.8：StarterPack 占位绑定成功（交互待确认）
else
	-- v28.8：未找到 StarterPack（修改稿：UI 根级新增新手包占位节点）
end
-- v3 复查：等级容器优先找根级，兜底 BoardingFrame（登机界面若也放等级区则仍可绑定），并输出命中日志便于控制台核对
local levelFrame = findAny(root, {"LevelLabel", "LevelFrame", "Level", "LevelArea", "等级"}, "Frame")
	or findAny(boarding, {"LevelLabel", "LevelFrame", "Level", "LevelArea", "等级"}, "Frame")
	or findAny(root, {"LevelLabel", "LevelFrame", "Level", "LevelArea", "等级"})
if not levelFrame then
	uwarn("[RocketIncremental] 未找到等级容器（候选：LevelLabel/LevelFrame/Level/LevelArea/等级；位置：根级或 BoardingFrame）")
else
	-- v28.8：等级容器已绑定（命中日志已移除）
end
-- 设计文档（六、UI设计）：LevelFillArea 为经验条背景容器（Frame, ClipDescendants=true），尺寸固定不动；
-- 其子节点 LevelFill 才是填充条（Xscale 0-1），经验进度只调 LevelFill 尺寸，容器尺寸不调整。
local levelFillArea = find(levelFrame, "LevelFillArea", "Frame")
	or findAny(levelFrame, {"LevelFillArea", "FillArea", "ExpFillArea", "经验填充", "ExpFill"}, "Frame")
	or find(levelFrame, "LevelFillArea")
local levelText  = findAny(levelFrame, {"LevelLabel", "LevelText", "LevelValue", "Lv", "LvLabel", "等级"}, "TextLabel")
	or findAny(levelFrame, {"LevelLabel", "LevelText", "LevelValue", "Lv", "LvLabel", "等级"}, "TextButton")
	or findAny(levelFrame, {"LevelLabel", "LevelText", "LevelValue", "Lv", "LvLabel", "等级"})
local levelExp   = findAny(levelFrame, {"Exp", "ExpLabel", "ExpText", "pix", "经验"}, "TextLabel")
-- 填充条：LevelFillArea 的子节点 LevelFill（Frame），经验进度只调它；容器尺寸不动
local levelFill = levelFillArea and find(levelFillArea, "LevelFill", "Frame")
if not levelFillArea then
	uwarn("[RocketIncremental] 未找到经验条填充容器（设计文档：LevelFillArea；经验条将不更新）")
end
if levelFillArea and not levelFill then
	uwarn("[RocketIncremental] 未找到经验条填充条子节点（设计文档：LevelFillArea>LevelFill；经验条将不更新，且不调整容器尺寸）")
end
if not levelText then
	uwarn("[RocketIncremental] 未找到等级数字文本（候选：LevelLabel/LevelText/LevelValue/Lv/等级）")
end
if not levelExp then
	uwarn("[RocketIncremental] 未找到经验文本（候选：Exp/ExpLabel/ExpText/pix/经验）")
end
local hBar       = find(root, "HeightProgress", "Frame")
local hBg        = find(hBar, "HeightProgressBG", "ImageLabel") or find(hBar, "HeightProgressBG", "Frame")   -- 文档：HeightProgressBG 为 ImageLabel
local bestLine   = find(hBar, "BestLine")
local playerImg  = find(hBar, "Player")
-- 用户在 Studio 里把 Player 摆在了 400km 位置（当前 Y.Scale=-0.05）。
-- 以这个点为 400km 锚点，向下一整条高度到 0km；不再写死 0/1 或像素值。
local hTopY = (playerImg and playerImg.Position.Y.Scale) or 0
local bTopY = (bestLine and bestLine.Position.Y.Scale) or 0

-- ---------- v45（用户拍板）：高度条按 5 个阶段**均分**映射 ----------
-- Y.Scale = 0 → 最高阶段顶（默认 400km），= 1 → 0km；每阶段占 1/5 高度，段内按 km 线性插值；
-- 超出范围**不钳制**（正常溢出到条外）。服务端 flying_start 会下发真实阶段高度覆盖默认值。
local STAGE_H = { 20, 48, 110, 220, 400 }
local function heightToScale(h)
	h = tonumber(h) or 0
	local n = #STAGE_H
	if n <= 0 then return 1 end
	local prev = 0
	for i = 1, n do
		local hi = STAGE_H[i]
		if h <= hi or i == n then
			local frac = (i - 1) / n + (h - prev) / math.max(hi - prev, 1e-6) / n
			return 1 - frac
		end
		prev = hi
	end
	return 1
end
-- 自己的头像永远在最上层（其他玩家 z=4）
if playerImg then playerImg.ZIndex = 10 end

-- ---------- v45：高度条上其他玩家的头像 ----------
local flyerIcons = {}   -- [userId] = ImageLabel
local function avatarUrl(uid)
	return "rbxthumb://type=AvatarHeadShot&id=" .. tostring(uid) .. "&w=60&h=60"
end
local function ensureFlyerIcon(uid)
	if not (hBar and playerImg) then return nil end
	local img = flyerIcons[uid]
	if img and img.Parent then return img end
	img = playerImg:Clone()
	img.Name = "Player_" .. tostring(uid)
	img.ZIndex = 4
	img.Image = avatarUrl(uid)
	img.Visible = true
	img.Parent = hBar
	flyerIcons[uid] = img
	return img
end
local function syncFlyers(list)
	if not (hBar and playerImg) then return end
	local seen = {}
	for _, item in ipairs(list or {}) do
		local uid = item.userId
		if uid and uid ~= player.UserId then
			seen[uid] = true
			local img = ensureFlyerIcon(uid)
			if img then
				local pos = img.Position
				img.Position = UDim2.new(pos.X.Scale, pos.X.Offset, hTopY + heightToScale(item.height or 0), pos.Y.Offset)
			end
		end
	end
	for uid, img in pairs(flyerIcons) do
		if not seen[uid] then
			img:Destroy()
			flyerIcons[uid] = nil
		end
	end
end
M.heightToScale = heightToScale   -- v45：调试/复用
M.syncFlyers = syncFlyers         -- v45：调试/复用

-- ---------- 飞行 HUD 控件 ----------
-- v6.19 修复：当前高度/当前速度/最高/倍率/加速度控件多别名兜底（与 AddMoney 等其它控件一致）。
-- 旧实现只认单一控件名（CurrentHeightLabel/CurrentSpeed/MaxHeightLabel/MultiplierLabel）：
-- 用户 UI 命名稍有出入即绑定 nil，setText 静默失效，"当前高度"永远显示 Studio 初始占位文本，
-- 表现为"飞行中当前高度显示非常不准确"（数字完全不动）。候选名覆盖常见英文/中文命名；
-- 仍全部未命中时输出 warn，控制台可明确看到绑定失败以便对齐命名。
local hudCurH   = findAny(flying, {"CurrentHeightLabel", "CurrentHeight", "HeightLabel", "HeightValue", "AltitudeLabel", "Alt", "高度"}, "TextLabel")
	or findAny(flying, {"CurrentHeightLabel", "CurrentHeight", "HeightLabel", "HeightValue", "AltitudeLabel", "Alt", "高度"})
local hudCurS   = findAny(flying, {"CurrentSpeed", "SpeedLabel", "SpeedValue", "Speed", "速度"}, "TextLabel")
	or findAny(flying, {"CurrentSpeed", "SpeedLabel", "SpeedValue", "Speed", "速度"})
local hudMaxH   = findAny(flying, {"MaxHeightLabel", "MaxHeight", "BestHeightLabel", "BestHeight", "RecordLabel", "Record", "最高"}, "TextLabel")
	or findAny(flying, {"MaxHeightLabel", "MaxHeight", "BestHeightLabel", "BestHeight", "RecordLabel", "Record", "最高"})
local hudMult   = findAny(flying, {"MultiplierLabel", "Multiplier", "MultLabel", "Mult", "倍率"}, "TextLabel")
	or findAny(flying, {"MultiplierLabel", "Multiplier", "MultLabel", "Mult", "倍率"})
local hudAddS   = findAny(flying, {"CurrentAddSpeed", "AddSpeedLabel", "AccelLabel", "Acceleration", "加速度"}, "TextLabel")
	or findAny(flying, {"CurrentAddSpeed", "AddSpeedLabel", "AccelLabel", "Acceleration", "加速度"})
if not hudCurH then uwarn("[RocketIncremental] 未找到当前高度控件（候选：CurrentHeightLabel/CurrentHeight/HeightLabel/AltitudeLabel/高度），当前高度将不更新") end
if not hudCurS then uwarn("[RocketIncremental] 未找到当前速度控件（候选：CurrentSpeed/SpeedLabel/SpeedValue/速度），当前速度将不更新") end
if not hudMaxH then uwarn("[RocketIncremental] 未找到最高高度控件（候选：MaxHeightLabel/BestHeightLabel/RecordLabel/最高），最高纪录将不更新") end
if not hudMult then uwarn("[RocketIncremental] 未找到倍率控件（候选：MultiplierLabel/MultLabel/倍率），倍率将不更新") end
if not hudAddS then uwarn("[RocketIncremental] 未找到加速度控件（候选：CurrentAddSpeed/AddSpeedLabel/AccelLabel/加速度），加速度将不更新") end
local hudAddM   = findAny(flying, {"AddMoney", "RewardLabel", "MoneyLabel", "Earnings", "CoinLabel", "收益", "EarnLabel"}, "TextLabel")
	or findAny(flying, {"AddMoney", "RewardLabel", "MoneyLabel", "Earnings", "CoinLabel", "收益", "EarnLabel"})
local needMoney = findAny(root, {"NeedMoney"}, "TextLabel") or find(root, "NeedMoney", "TextLabel")
local needMoneyBaseColor = needMoney and needMoney.TextColor3 or Color3.fromRGB(255, 255, 255)
if needMoney then needMoney.TextScaled = true end
local needMoneyMoney = 0
local currentRunCoin = 0   -- 2026-12-01：本局实时累计金币，用于差额实时递减
local needMoneyLevel = 1
local needMoneyData = nil
-- 2026-12-01：购买失败时在 NeedMoney 上临时显示原因（钱不够），避免“点了没反应”
local needMoneyFlashText = nil
local needMoneyFlashUntil = 0
local needMoneyFlashColor = nil
local function notify(text, secs, color)
	if not needMoney then return end
	needMoneyFlashText = tostring(text or "")
	needMoneyFlashUntil = os.clock() + (secs or 3)
	needMoneyFlashColor = color or Color3.fromRGB(255, 230, 120)
	needMoney.Text = needMoneyFlashText
	needMoney.TextColor3 = needMoneyFlashColor
	needMoney.TextStrokeTransparency = 0
	needMoney.TextStrokeColor3 = Color3.fromRGB(0, 0, 0)
end

-- ---------- 撞击扣速显示（修改稿：控件命名改为 SpeedLossLabel，替代原 SubjectSpeed/SubSpeed；多行滚动，最多3行、超出移除最旧、每条1秒后消失） ----------
local subSpeed = findAny(flying, {"SpeedLossLabel", "SubjectSpeed", "SubSpeed", "SpeedLoss", "SubLabel", "扣速"}, "TextLabel")
-- 命中 Label / 未命中则新建分支
if not subSpeed then
	subSpeed = Instance.new("TextLabel")
	subSpeed.Name = "SubSpeed"
	subSpeed.Size = UDim2.new(1, 0, 0, 24)
	subSpeed.BackgroundTransparency = 1
	subSpeed.Text = ""
	subSpeed.TextColor3 = Color3.new(1, 0.55, 0.55)
	subSpeed.TextStrokeTransparency = 0.5
	subSpeed.Font = Enum.Font.GothamBold
	subSpeed.TextSize = 16
	subSpeed.TextWrapped = true
	if hudAddM then
		subSpeed.AnchorPoint = Vector2.new(0.5, 0)
		subSpeed.Position = UDim2.new(hudAddM.Position.X.Scale, hudAddM.Position.X.Offset,
			hudAddM.Position.Y.Scale, hudAddM.Position.Y.Offset + 30)
	else
		subSpeed.AnchorPoint = Vector2.new(0.5, 0)
		subSpeed.Position = UDim2.new(0.5, 0, 0.8, 0)
	end
	subSpeed.Parent = flying
	subSpeed.Visible = false   -- v6.2：新建分支同样初始隐藏
end
if subSpeed then subSpeed.Visible = false end   -- v6.2：命中既有 Label 时初始隐藏，未碰撞前不露出
local subLines = {}   -- 每条 { id = 序号, text = 文本 }
local subSeq = 0
local function refreshSubSpeed()
	if not subSpeed then return end
	local parts = {}
	for _, rec in ipairs(subLines) do
		table.insert(parts, rec.text)
	end
	setText(subSpeed, table.concat(parts, "\n"))
	-- v6.2：无扣速行时隐藏 Label，有行时显示（未碰撞/行清空后不露出空标签）
	subSpeed.Visible = (#parts > 0)
end
local function pushSubSpeed(text)
	subSeq += 1
	local id = subSeq
	table.insert(subLines, { id = id, text = text })
	if #subLines > 3 then table.remove(subLines, 1) end
	refreshSubSpeed()
	-- v5.4：提示保留 1s → 1.8s，撞云后减速数值有足够时间看清
	task.delay(1.8, function()
		for i, rec in ipairs(subLines) do
			if rec.id == id then
				table.remove(subLines, i)
				refreshSubSpeed()
				break
			end
		end
	end)
end

-- v5.3：状态切换时清空扣速记录（防下一轮飞行残留旧减速行）
local function clearSubSpeed()
	subLines = {}
	refreshSubSpeed()
end

-- 2026-12-01：设计里预放的 ObstacleMoney 静态行不启用，运行时移除；改用世界空间飘字。
local designedObstacleMoney = findAny(flying, {"ObstacleMoney", "ObstacleCoin", "BumpMoney", "障碍奖励", "撞币"}, "TextLabel")
	or findAny(flying, {"ObstacleMoney", "ObstacleCoin", "BumpMoney", "障碍奖励", "撞币"})
if designedObstacleMoney then designedObstacleMoney:Destroy() end
local function refreshObstacleMoney() end
local function pushObstacleMoney() end
local function clearObstacleMoney() end

-- ---------- 燃料倒计时（设计文档：FuelProcess > FuelBG(背景层) > FuelArea(Frame, ClipDescendants=true) > FuelFill(进度条) + Time(TextLabel, 原 FuelTime，不加秒单位)） ----------
-- FuelArea 是背景/裁剪容器（不调尺寸），真正被调尺寸的是其子节点 FuelFill（Yscale 0-1）
local fuelProcess = find(flying, "FuelProcess", "Frame")
local fuelArea = find(fuelProcess, "FuelArea", "Frame")
	or findAny(fuelProcess, {"FuelArea", "FuelFillArea", "燃料填充"}, "Frame")
	or find(fuelProcess, "FuelArea")
local fuelFill = find(fuelArea, "FuelFill", "Frame")
	or findAny(fuelArea, {"FuelFill", "Fill", "燃料填充条", "进度条"}, "Frame")
	or find(fuelArea, "FuelFill")
local fuelTimeLabel = findAny(fuelProcess, {"Time", "FuelTime", "FuelTimeLabel", "燃料时间"}, "TextLabel")
	or find(fuelProcess, "Time") or find(fuelProcess, "FuelTime")
if fuelProcess and not fuelArea then
	uwarn("[RocketIncremental] 已找到燃料容器但未找到 FuelArea（设计文档：FuelProcess>FuelArea，燃料进度将不更新）")
end
if fuelProcess and fuelArea and not fuelFill then
	uwarn("[RocketIncremental] 已找到 FuelArea 但未找到其子节点 FuelFill（设计文档：FuelArea>FuelFill；燃料进度将不更新，且不调整容器尺寸）")
end
if fuelProcess and not fuelTimeLabel then
	uwarn("[RocketIncremental] 已找到燃料容器但未找到 Time/FuelTime 文本（设计文档：FuelProcess>Time，候选：Time、FuelTime）")
end

-- 玩家头像介入（v3 修复）：GetService 不再裸调（Roblox 旧环境无 Thumbnails 服务会报错中断），
-- 先 pcall 尝试 Thumbnails / ThumbnailService，拿不到头像则回退官方 HTTP 头像接口；仅设置 Image 属性，不改其它属性
task.spawn(function()
	local url = nil
	local thumbnails = nil
	local okSvc = pcall(function() thumbnails = game:GetService("Thumbnails") end)
	if not okSvc or not thumbnails then
		okSvc = pcall(function() thumbnails = game:GetService("ThumbnailService") end)
	end
	if okSvc and thumbnails then
		local ok, u = pcall(function()
			return thumbnails:GetUserThumbnailAsync(player.UserId, Enum.ThumbnailType.HeadShot, Enum.ThumbnailSize.Size60x60)
		end)
		if ok then url = u end
	end
	if (not url or url == "") then
		url = "https://www.roblox.com/headshot-thumbnail/image?userId=" .. tostring(player.UserId) .. "&width=60&height=60&format=png"
	end
	if playerImg and url then
		playerImg.Image = url
	else
		uwarn("[RocketIncremental] 头像介入失败：未找到 Player 游标或无法获取头像 URL")
	end
end)

-- ---------- 登机 / 蓄力 ----------
local chargeBar = find(boarding, "ChargeBar")
-- 文档（六、UI设计）：ChargeBar/ChargeBarBG/ChargeBarFill 均为 ImageLabel（蓄力条填充），优先 ImageLabel
local chargeFill = findAny(chargeBar, {"ChargeBarFill"}, "ImageLabel")
	or findAny(chargeBar, {"ChargeBarFill"}, "Frame")
local broost    = find(boarding, "broost")
-- v-next 修复：CountdownLabel 不一定挂在 BoardingFrame 下（实测可能在 BoostingFrame 等与登机面板同级的容器里），
-- 只在 boarding 里找会得到 nil → 倒计时文本永远不显示、Client_FX 也拿不到"点火中"信号（表现为
-- "点了发射没有倒计时、也没有预喷特效，5 秒后直接飞天"）。这里补 UI 根级兜底查找。
local countdown = find(boarding, "CountdownLabel", "TextLabel")
	or findAny(root, {"CountdownLabel", "Countdown", "倒计时"}, "TextLabel")
	or findAny(root, {"CountdownLabel", "Countdown", "倒计时"})
-- 修改稿：删除 BoardingFrame>LaunchButton（点火逻辑改为 broost：首次点击启动倒计时后进入蓄力阶段），不再绑定
-- v3 修复：取消按钮多别名兜底（CancelButton/Cancel/CancelBtn/取消/取消按钮），用户 UI 命名不一致仍能绑定
-- 再兜底：若按钮不在 BoardingFrame 而在 UI 根级，用安全别名（仅 CancelButton/CancelBtn，避免误绑其它面板"取消"）再扫一次
local cancelBtn = findAny(boarding, {"CancelButton", "Cancel", "CancelBtn", "取消", "取消按钮"}, "TextButton")
	or findAny(boarding, {"CancelButton", "Cancel", "CancelBtn", "取消", "取消按钮"}, "ImageButton")
	or findAny(root, {"CancelButton", "CancelBtn"}, "TextButton")
	or findAny(root, {"CancelButton", "CancelBtn"}, "ImageButton")
if cancelBtn then
	-- v28.8：已绑定登机取消按钮（命中日志已移除）
else
	uwarn("[RocketIncremental] 未找到登机取消按钮（候选：CancelButton/Cancel/CancelBtn/取消/取消按钮），点击取消将无响应")
end

local coeff = 0.8
local launchMin = 0.8
local launchMax = 1.2   -- 0.8–1.2；不点击自动蓄到 1.0，长按满 5 秒到 1.2
local autoT = 0          -- 自动蓄力已累计秒数（上限 CHARGE_SECONDS）
local holdTicks = 0      -- 长按累计 tick 数（上限 CHARGE_TICKS）
local chargeProgress = 0 -- 0..1：自动 0.5 + 长按 0.5
local charging = false
local launched = false         -- v3：本局已起飞（防重复发射）
local ignitionOn = false        -- 用户修正：首次点击 broost 启动点火倒计时后置 true，进入可蓄力状态（倒计时协程/起飞/取消时清 false）
local countdownTask = nil      -- 点火倒计时协程（startIgnition 启动，归零自动起飞）
local chargeTask = nil         -- v3：蓄力协程
local displayWorldBest = 0     -- v3：客户端显示的世界最高纪录（hud 突破时更新）
local boardActive = false      -- v3 复查：登机中标志（boarding 广播置 true，结算/取消/脱离置 false，防未登机发射）
local flightConfirmed = false  -- v3 修复：起飞确认标志（收到 flying_start/settle/log 任一服务端广播即置 true）
local autoReady = false        -- v3 复查：AUTO 等待登机标志（登机广播置 true，结算后清 false）
local autoOn = false           -- v4：AUTO 自动循环开关（声明提前，供手动长按蓄力接管时停用）
local autoBtn = nil            -- AUTO 按钮（AUTO 区域绑定；提前声明供 setAutoOn 恢复文本）
local autoBaseText = "AUTO"    -- AUTO 按钮原始文本（setAutoOn 开关时恢复）
local autoMoving = false       -- 自动行走中标志（玩家移动检测跳过 MoveTo 阶段）
local autoClicking = false     -- v5.1：AUTO 模拟点击发射按钮标志（防止 beginHoldCharge 把 AUTO 当手动操控关闭）

-- AUTO 开关统一入口：同步按钮文本（支持 TextButton 及 ImageButton+TextLabel）；玩家手动操作（移动/跳跃/取消登机/蓄力）自动关闭
local function setAutoText(txt)
	if not autoBtn then return end
	if autoBtn:IsA("TextButton") then
		autoBtn.Text = txt
	elseif autoBtn:IsA("ImageButton") then
		local lbl = autoBtn:FindFirstChildOfClass("TextLabel")
		if lbl then lbl.Text = txt end
	end
end
local function setAutoOn(v)
	autoOn = v
	setAutoText(v and (autoBaseText .. " ON") or autoBaseText)
end

-- v5：玩家手动操作自动取消 AUTO —— 键盘移动键 / 跳跃 / 取消登机 / 手动蓄力（beginHoldCharge）
local uisAuto = game:GetService("UserInputService")
uisAuto.InputBegan:Connect(function(input, gpe)
	if gpe then return end
	if not autoOn then return end
	if input.UserInputType == Enum.UserInputType.Keyboard then
		local k = input.KeyCode
		if k == Enum.KeyCode.W or k == Enum.KeyCode.A or k == Enum.KeyCode.S or k == Enum.KeyCode.D
			or k == Enum.KeyCode.Up or k == Enum.KeyCode.Down or k == Enum.KeyCode.Left or k == Enum.KeyCode.Right then
			setAutoOn(false)
		end
	end
end)
local function bindJumpWatch(char)
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if hum then
		hum.Jumping:Connect(function()
			if autoOn then setAutoOn(false) end
		end)
	end
end
if player.Character then bindJumpWatch(player.Character) end
player.CharacterAdded:Connect(bindJumpWatch)

local CHARGE_SECONDS = 5   -- 发射倒计时秒数（init 广播由 Config.launchCountdownSeconds 覆盖；同时驱动点火倒计时 N→1 与蓄满时长）
local CHARGE_TICKS = 100   -- 蓄力点击次数/tick 数（init 广播由 Config.launchChargeTicks 覆盖；每次涨幅 1/tick、tick 间隔 = 倒计时/tick）

local function updateChargeBar()
	local p = math.clamp(chargeProgress, 0, 1)
	if chargeFill then
		chargeFill.Size = UDim2.new(p, 0, 1, 0)
		-- 颜色跟随进度：低=红橙，中=黄，高=绿
		local c
		if p < 0.5 then
			c = Color3.fromRGB(255, 90, 60):Lerp(Color3.fromRGB(255, 210, 60), p / 0.5)
		else
			c = Color3.fromRGB(255, 210, 60):Lerp(Color3.fromRGB(80, 255, 120), (p - 0.5) / 0.5)
		end
		if chargeFill:IsA("Frame") then
			chargeFill.BackgroundColor3 = c
		elseif chargeFill:IsA("ImageLabel") then
			chargeFill.ImageColor3 = c
		end
	end
	if broost and broost:IsA("TextLabel") then
		broost.Text = string.format("Charge %.0f%%", p * 100)
	end
end

-- 自动蓄力 5 秒匀速涨到 0.5（= 倍率 1.0）；点击/长按按 1/CHARGE_TICKS 直接填满整条（20 次满 → 1.2）。
local function refreshCharge()
	local autoPart = math.clamp(autoT / math.max(CHARGE_SECONDS, 0.01), 0, 1) * 0.5
	local clickPart = math.clamp(holdTicks / math.max(CHARGE_TICKS, 1), 0, 1)
	chargeProgress = math.clamp(autoPart + clickPart, 0, 1)
	coeff = launchMin + chargeProgress * (launchMax - launchMin)
	updateChargeBar()
end

local function resetChargeState()
	autoT = 0
	holdTicks = 0
	chargeProgress = 0
	coeff = launchMin
	updateChargeBar()
end

-- 不点击也自己涨：登机期间每 0.05s 加一点，5s 到 1.0；起飞/离机后停。
task.spawn(function()
	local step = 0.05
	while true do
		task.wait(step)
		if ignitionOn and not launched then
			autoT = math.min(autoT + step, CHARGE_SECONDS)
			refreshCharge()
		end
	end
end)

-- ---------- 点火 / 蓄力（设计文档：删除 LaunchButton；broost 首次点击启动倒计时、再长按蓄力、蓄满 5 秒自动起飞，满蓄力 1.5 倍率） ----------
-- broost 为按钮（TextButton/ImageButton）：MouseButton1Down/Up 长按
-- broost 为文本（TextLabel，修改稿形态）或缺失：InputBegan/InputEnded 长按，缺失时用整个登机面板兜底
-- CountdownLabel 保留：点火后显示倒计时 5→1；蓄力期间同步显示剩余蓄力秒数（5→1），满蓄力显示 0，起飞/取消时隐藏

-- v3 修复：安全取消协程，防止从协程自身内部取消自己抛 "cannot cancel thread" 中断起飞流程
local function cancelTaskSafe(t)
	if t then
		pcall(task.cancel, t)
	end
end

-- CHARGE_SECONDS / CHARGE_TICKS 已在上方蓄力段声明，此处不再重复 local（避免 init 只覆盖到后声明）

-- v-next：把「点火中」状态写到 UI 根属性上——Client_FX 用倒计时控件可见性兜底判断点火，
-- 控件找不到/被别的面板挡住时还能靠这个属性触发预喷特效（AUTO 自动流程尤其需要）。
local function setIgnitingFlag(on)
	pcall(function()
		-- 写在 PlayerGui 上：UI 根可能是 Folder>ScreenGui 两层，PlayerGui 是唯一双方都能拿到的实例
		if pg then pg:SetAttribute("RocketIgniting", on and true or false) end
	end)
end

local function resetLaunchState()
	launched = false
	charging = false
	ignitionOn = false
	setIgnitingFlag(false)
	resetChargeState()
	if M.stopCountdown then M.stopCountdown() end
	if countdownTask then cancelTaskSafe(countdownTask); countdownTask = nil end
	if chargeTask then cancelTaskSafe(chargeTask); chargeTask = nil end
	if countdown then countdown.Visible = false end
end

local function doLaunch()
	if launched then return end
	if not boardActive then
		uwarn("[RocketIncremental] 未登机，忽略发射请求")   -- 控制台观察点：防未登机空飞
		resetLaunchState()
		return
	end
	launched = true
	charging = false
	ignitionOn = false
	setIgnitingFlag(false)
	if M.stopCountdown then M.stopCountdown() end
	if countdownTask then cancelTaskSafe(countdownTask); countdownTask = nil end
	if chargeTask then cancelTaskSafe(chargeTask); chargeTask = nil end
	if countdown then countdown.Visible = false end
	LaunchEvent:FireServer(coeff)
	flightConfirmed = false   -- v3 修复：本轮起飞确认重置
	task.spawn(function()
		task.wait(3)
		if not flightConfirmed then
			uwarn("[RocketIncremental] 服务端未确认起飞（可能未登机或服务端异常），回大厅")
			boardActive = false
			M.flyingState = false
			setState("lobby")
		end
	end)
	-- v-next：不再在点火瞬间切飞行 UI——等服务端 flying_start 确认后再切（1.5s 兜底），
	-- 否则"倒计时刚结束、火箭还没动，界面已经变成飞行 HUD"。
	task.spawn(function()
		local deadline = os.clock() + 1.5
		while not flightConfirmed and os.clock() < deadline do
			task.wait(0.05)
		end
		if launched then setState("flying") end
	end)
	resetChargeState()
	M.flyingState = true
	-- 注意：这里不再 setState("flying")，切换时机交给上面等 flying_start 的协程
end

-- 点火倒计时 + 蓄力（用户修正：第一次点击 broost 开始倒计时，之后进入可蓄力状态；
-- 长按蓄力每 0.05s 涨 1%，蓄满 5 秒自动起飞；倒计时归零也自动起飞；点一下不飞、松手不飞）
local function startIgnition()
	if launched or ignitionOn then return end
	if not boardActive then
		uwarn("[RocketIncremental] 未登机，忽略点火")
		return
	end
	ignitionOn = true
	setIgnitingFlag(true)
	autoT = 0   -- 自动蓄力只在点火后的倒计时 5 秒内进行
	refreshCharge()
	if M.startCountdown then M.startCountdown() end
	if countdown then countdown.Visible = true end
	-- 兜底：点火期间登机面板必须是可见的（倒计时数字就挂在里面）。
	-- AUTO 自动流程里实测面板可能在点火瞬间不可见，导致"看不到倒计时、特效也被判定为下飞机"。
	if boarding then boarding.Visible = true end
	-- 倒计时协程：5→1 逐秒显示，归零自动起飞（按当前蓄力倍率，未蓄力按下限发射）
	if countdownTask then cancelTaskSafe(countdownTask); countdownTask = nil end
	countdownTask = task.spawn(function()
		local remain = CHARGE_SECONDS
		while remain > 0 and not launched and ignitionOn do
			if countdown then countdown.Text = tostring(remain) end
			task.wait(1)
			remain = remain - 1
		end
		if not launched and ignitionOn then
			-- 异步调用起飞，避免在倒计时协程内取消自身导致起飞流程中断
			task.spawn(doLaunch)
		end
	end)
end

-- 按下/长按：开始蓄力（每 tick 涨 1/CHARGE_TICKS、tick 间隔 = CHARGE_SECONDS/CHARGE_TICKS，默认 5 秒蓄满自动起飞）；点火倒计时改为按下+松手才启动（见 releaseCharge）
local function beginHoldCharge()
	if launched then return end
	if not boardActive then
		uwarn("[RocketIncremental] 未登机，忽略蓄力")
		return
	end
	if autoOn and not autoClicking then
		setAutoOn(false)
		uwarn("[RocketIncremental] 玩家手动操控，AUTO 已停止")
	end
	charging = true
	if countdown then countdown.Visible = true end
	if chargeTask then cancelTaskSafe(chargeTask); chargeTask = nil end   -- 防重复蓄力协程叠加双倍速率
	chargeTask = task.spawn(function()
		while charging do
			-- 每 tick 加 1/CHARGE_TICKS（默认 100 tick），tick 间隔 = CHARGE_SECONDS/CHARGE_TICKS（默认 0.05s）
			holdTicks = math.min(CHARGE_TICKS, holdTicks + 1)
			refreshCharge()
			-- 倒计时文本由点火倒计时协程（countdownTask）独占更新；蓄力协程不再写 countdown.Text，
			-- 避免点击 broost 启动蓄力时把正在递减的倒计时刷回 5（表现为"点击重置倒计时"）
			if chargeProgress >= 1 then
				-- 蓄力蓄满：自动起飞（不等待松手）；异步调用避免在蓄力协程内取消自身导致起飞流程中断
				charging = false
				task.spawn(doLaunch)
				return
			end
			task.wait(CHARGE_SECONDS / CHARGE_TICKS)
		end
	end)
end

-- 松手：停止蓄力；若为点火倒计时尚未启动的首次完整点击（按下+松手），此时才启动倒计时
local function releaseCharge()
	if not charging then return end
	if not launched and not ignitionOn and boardActive then startIgnition() end
	charging = false
	if chargeTask then cancelTaskSafe(chargeTask); chargeTask = nil end
end

-- 长按热区绑定：按钮用 MouseButton 事件；文本用 GuiObject Input 事件；broost 缺失时用整个登机面板兜底
-- 点火倒计时在松手（首次完整点击）时启动，按下仅开始蓄力
local function bindHoldHotArea(obj)
	if not obj then return end
	if obj:IsA("TextButton") or obj:IsA("ImageButton") then
		obj.MouseButton1Down:Connect(function() beginHoldCharge() end)
		obj.MouseButton1Up:Connect(function() releaseCharge() end)
	else
		obj.InputBegan:Connect(function(input, gpe)
			if gpe then return end
			if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
				if input.State == Enum.InputState.Begin then beginHoldCharge() end
			end
		end)
		obj.InputEnded:Connect(function(input, gpe)
			if gpe then return end
			if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
				if input.State == Enum.InputState.End then releaseCharge() end
			end
		end)
	end
end

if broost then
	bindHoldHotArea(broost)
	installPressFeedback(broost)
else
	uwarn("[RocketIncremental] 未找到 broost（修改稿：BoardingFrame>broost），将用整个登机面板作为长按热区")
	bindHoldHotArea(boarding)
end
-- 兜底：长按期间鼠标/手指滑出控件时 InputEnded 不触发，全局 InputEnded 补一次松手
local uisHold = game:GetService("UserInputService")
uisHold.InputEnded:Connect(function(input, gpe)
	if gpe then return end
	if charging and (input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch) then
		releaseCharge()
	end
end)

-- v3 修复：取消登机统一入口（防重入 0.5s 冷却；重置状态 + 服务端复位 + 回大厅）
-- v81：Flight 未注册/尚未装配完成时的兜底——直接按当前角色恢复相机，
-- 避免“登机后下机，镜头还钉在火箭上”。
local function forceRestoreCamera()
	local cam = workspace.CurrentCamera
	if not cam then return end
	local chr = player.Character
	local hum = chr and chr:FindFirstChildOfClass("Humanoid")
	if cam.CameraType == Enum.CameraType.Scriptable then
		cam.CameraType = Enum.CameraType.Custom
	end
	if hum then cam.CameraSubject = hum end
end

local lastCancelTick = 0
local function cancelBoarding()
	if tick() - lastCancelTick < 0.5 then return end
	lastCancelTick = tick()
	resetLaunchState()
	boardActive = false   -- v3 复查：取消登机后清除登机标志
	autoReady = false   -- v4：取消登机同时清除 AUTO 等待标志，防 AUTO 误判已登机
	if autoOn then setAutoOn(false) end   -- v5：取消登机视为手动干预，自动关闭 AUTO
	if type(M.stopCameraFollow) == "function" then
		M.stopCameraFollow()   -- v3：取消登机恢复默认相机（同时清除 followRocket）
	else
		-- v6.31.1：Flight 未注册 stopCameraFollow 时不再抛 nil（与 boarding 分支 startCameraFollow 防御一致），
		-- 取消登机流程继续执行 DeboardEvent / setState("lobby")，保证登机状态可正常退出
		-- 未注册时直接走 forceRestoreCamera，不刷警告
		forceRestoreCamera()
	end
	DeboardEvent:FireServer()   -- 服务端恢复角色可见与火箭状态
	clearSubSpeed()   -- v5.3：取消登机清空扣速行
	clearObstacleMoney()   -- v6.31：取消登机清空撞击加币行
	setState("lobby")
end

if cancelBtn then
	cancelBtn.MouseButton1Click:Connect(cancelBoarding)
	installPressFeedback(cancelBtn)
	-- v3 修复：兜底坐标命中——若 CancelButton 被其它全屏控件遮挡导致 MouseButton1Click 不触发，
	-- 通过 InputBegan 检测点击位置是否落在按钮矩形内，命中同样执行取消（防误触：仅登机界面可见时生效）
	local uis = game:GetService("UserInputService")
	uis.InputBegan:Connect(function(input, gpe)
		if gpe then return end
		if input.UserInputType ~= Enum.UserInputType.MouseButton1 and input.UserInputType ~= Enum.UserInputType.Touch then return end
		if not (cancelBtn and cancelBtn.Visible and cancelBtn.AbsoluteSize.X > 0 and boarding and boarding.Visible) then return end
		local p = input.Position
		local abs = cancelBtn.AbsolutePosition
		local sz = cancelBtn.AbsoluteSize
		if p.X >= abs.X and p.X <= abs.X + sz.X and p.Y >= abs.Y and p.Y <= abs.Y + sz.Y then
			cancelBoarding()
		end
	end)
end

-- ---------- 飞行中脱离（问题4：飞行中也提供离机入口，恢复角色与相机） ----------
-- UI 层级表 FlyingFrame 无脱离按钮，按常见别名兜底查找；用户后续在 FlyingFrame 补同名按钮即可生效
local exitBtn = find(flying, "ExitButton", "TextButton") or find(flying, "ExitButton", "ImageButton")
	or find(flying, "DeboardButton", "TextButton") or find(flying, "DeboardButton", "ImageButton")
	or find(flying, "LeaveButton", "TextButton") or find(flying, "LeaveButton", "ImageButton")

local function deboardLocally()
	resetLaunchState()
	M.flyingState = false
	boardActive = false   -- v3 复查：脱离后清除登机标志
	if type(M.stopCameraFollow) == "function" then
		M.stopCameraFollow()   -- v6.31.1：防御式调用（Flight 未注册时跳过，不再抛 nil）
	else
		-- 未注册时直接走 forceRestoreCamera，不刷警告
		forceRestoreCamera()
	end
	clearSubSpeed()   -- v5.3：脱离飞行清空扣速行
	clearObstacleMoney()   -- v6.31：脱离飞行清空撞击加币行
	setState("lobby")
end

if exitBtn then
	exitBtn.MouseButton1Click:Connect(function()
		deboardLocally()
		DeboardEvent:FireServer()
	end)
	installPressFeedback(exitBtn)
end

-- ---------- 大厅：商店 / 重生 / AUTO ----------
local shopBtn = findAny(lobby, {"ShopButton", "ShopBtn", "OpenShop", "商店", "商店按钮"}) or find(lobby, "ShopButton", "TextButton") or find(lobby, "ShopButton", "ImageButton")
local shopPanel = findAny(lobby, {"ShopPanel", "Shop", "ShopFrame", "ShopUi", "商店"}) or find(lobby, "ShopPanel")
-- v7.8：商店节点缺失时显式提示（"商店打不开"常见原因：节点名/层级与代码期望不符）
if not shopBtn then uwarn("[RocketIncremental] 商店按钮未找到（lobby 下缺 ShopButton 节点，已尝试 ShopButton/ShopBtn/OpenShop/商店/商店按钮）") end
if not shopPanel then uwarn("[RocketIncremental] 商店面板未找到（lobby 下缺 ShopPanel 节点，已尝试 ShopPanel/Shop/ShopFrame/ShopUi/商店）") end
local rebirthPanel = nil   -- 提前声明：供商店打开互斥关闭重生弹窗使用（RebirthPanel 块后续赋值）
-- ---------- 商店 ShopPanel（v6.31 按设计文档「六、UI设计」真实节点树重写） ----------
-- 文档节点树：ShopPanel > Fuel/Thrust(TextButton 商品项，可选中互斥) ；每项含 Price1/2(TextLabel 价格)
-- 与 Change1/2(Frame) > Before/After(TextLabel 前后值)；Buy(TextButton) 购买当前选中项；
-- Header(TextLabel) 标题 / Close(ImageButton) 关闭 / ShopBG(ImageLabel) 背景。
-- 删除原 BuyFuelButton/BuyRocketButton/FuelTabButton/RocketTabButton/Choose 等臆造节点。
local updateShop = nil
if shopPanel then shopPanel.Visible = false end

-- ---------- 模态防误关（v7.6，问题1） ----------
-- 排查结论：Client_UI.lua 内商店/重生面板本无"点面板外关闭"绑定（仅 ShopButton toggle / Close / 互斥），
-- 误关闭来源只能在 .rbxl 结构层（全屏透明按钮等，本地无该文件可查）。采用"防御式恢复"兜底：
-- 面板打开期间（panelKeepOpen=true），任何外部逻辑把 Visible 置 false 都视为误关并同帧恢复为打开；
-- 主动关闭（Close / 确认重生 / 弹窗互斥 / ShopButton toggle 关）必须先走 closePanel 置 false 豁免恢复。
-- 不引入全屏遮罩：遮罩 ZIndex 无法同时做到"挡住外部点击、放行面板内按钮"，恢复式方案无此冲突。
local panelKeepOpen = {}
local function hookKeepOpen(panel)
	panel:GetPropertyChangedSignal("Visible"):Connect(function()
		if panel.Visible then
			panelKeepOpen[panel] = true
			return
		end
		if panelKeepOpen[panel] == false then
			panelKeepOpen[panel] = nil   -- 主动关闭：豁免恢复
			return
		end
		task.delay(0, function()
			if panelKeepOpen[panel] ~= false and not panel.Visible then
				panel.Visible = true
			end
		end)
	end)
end
local function closePanel(panel)
	panelKeepOpen[panel] = false
	panel.Visible = false
end
-- hookKeepOpen 已移除：它会把任何非 closePanel 的关闭强制恢复成打开，导致按钮 toggle 被弹回。
-- 面板关闭统一走 closePanel（Visible=false），不再做恢复。
if shopBtn and shopPanel then
	shopBtn.MouseButton1Click:Connect(function()
		-- v7.6：主动开关走 closePanel 豁免（toggle 关闭不会被防误关恢复；互斥关闭重生同样豁免）
		if shopPanel.Visible then
			closePanel(shopPanel)
		else
			shopPanel.Visible = true
		end
		if shopPanel.Visible and rebirthPanel then closePanel(rebirthPanel) end   -- 弹窗互斥：打开商店时隐藏重生弹窗
	end)
	installPressFeedback(shopBtn)
	-- Close(ImageButton) 关闭商店（文档：ShopPanel>Close ImageButton）
	local closeBtn = find(shopPanel, "Close", "ImageButton") or find(shopPanel, "Close", "TextButton")
		or find(shopPanel, "CloseButton", "ImageButton") or find(shopPanel, "CloseButton", "TextButton")
	if closeBtn then
		closeBtn.MouseButton1Click:Connect(function() closePanel(shopPanel) end)   -- v7.6：主动关闭豁免恢复
		installPressFeedback(closeBtn)
	end
	-- 价格显示：按 config 数值自身小数位展示（写 2.5 显示 2.5、写 49 显示 49、写 0.18 显示 0.18），禁止取整
	-- v7.8：千分位整数（商店推力 N 显示用，>=1000 时走此格式）
	local function formatInt(v)
		v = tonumber(v) or 0
		local neg = v < 0
		local s = tostring(math.floor(math.abs(v)))
		local parts = {}
		while #s > 3 do
			table.insert(parts, 1, s:sub(-3))
			s = s:sub(1, -4)
		end
		table.insert(parts, 1, s)
		return (neg and "-" or "") .. table.concat(parts, ",")
	end
	local function fmtPrice(v)
		if type(v) ~= "number" then
			if v == nil then return "--" end   -- v6.31.1：数值未推送/未配置时显示占位，避免裸 "nil" 串
			return tostring(v)
		end
		-- v9.31：千分位（整数部分逗号分隔），小数位保留原精度（去尾零）
		local neg = v < 0
		local av = math.abs(v)
		local intPart = math.floor(av)
		local fracStr = string.format("%.10f", av - intPart):gsub("^0%.?", ""):gsub("0+$", "")
		local s = formatInt(intPart)
		if fracStr ~= "" then s = s .. "." .. fracStr end
		return (neg and "-" or "") .. s
	end
	-- 商店选中态：Fuel/Thrust 商品项可选中（背景变深、互斥），Buy 购买当前选中项
	local shopSel = { currentKind = nil }   -- currentKind: "fuel"/"thrust"
	local shopData = nil   -- v7.6：缓存最近一次 init 广播（fuelId/rocketId 供上限判断）
	local maxFuel, maxRocket = 7, 13   -- v7.6：上限由服务端 init 推送覆盖（燃料 10 档/火箭 13 档，含扩展表）
	local shopBuy = { btn = nil }   -- v7.6：Buy 按钮引用前置声明，供 updateBuyText/selectItem 闭包安全捕获
	local function updateBuyText(kind)
		if not shopBuy.btn then return end
		local isMax
		if kind == "rocket" then
			-- 2026-11-29：按型号自己的档位序列判断上限（老火箭 7 档、新火箭 5 档）
			isMax = shopData and shopData.nextRocketId == nil
		else
			isMax = shopData and shopData.fuelId and maxFuel and shopData.fuelId >= maxFuel
		end
		-- v7.6：升级已达上限时 Buy 文本改「上限」（任务要求），After 已有 MAX 逻辑保持
		shopBuy.btn.Text = isMax and "MAX" or "Buy"
	end
	local shopItemMeta = {}   -- item -> { origColor, origTrans }
	local function setItemSelected(item, selected)
		if not item then return end
		local meta = shopItemMeta[item]
		if not meta then return end
		if selected then
			item.BackgroundColor3 = Color3.fromRGB(0, 170, 255)   -- 选中态：高亮蓝色背景
			item.BackgroundTransparency = 0.35
		else
			item.BackgroundColor3 = meta.origColor
			item.BackgroundTransparency = meta.origTrans
		end
	end
	local function selectItem(item, kind)
		if not item then return end
		shopSel.currentKind = kind
		for other, meta in pairs(shopItemMeta) do
			if other ~= item then setItemSelected(other, false) end
		end
		setItemSelected(item, true)
		updateBuyText(kind == "thrust" and "rocket" or kind)   -- v7.6：切换选中项同步 Buy 文本（上限→MAX）
	end
	-- 商品项通用绑定（文档：Fuel/Thrust 为 TextButton，内含 Price1/2 与 Change1/2>Before/After）
	-- kind: "fuel"/"thrust"；priceLabel: "Price1"/"Price2"；changeName: "Change1"/"Change2"
	local function bindItem(itemName, kind, priceLabel, changeName)
		local item = find(shopPanel, itemName, "TextButton") or find(shopPanel, itemName, "ImageButton")
			or find(shopPanel, itemName)
		if not item then
			uwarn("[RocketIncremental] 商店缺少商品项节点（设计文档：ShopPanel>" .. itemName .. " TextButton），该项无法选择")
			return
		end
		shopItemMeta[item] = { origColor = item.BackgroundColor3, origTrans = item.BackgroundTransparency }
		local price = find(item, priceLabel, "TextLabel") or find(item, "Price", "TextLabel")
		if not price then uwarn("[RocketIncremental] 商店商品项缺价格节点（设计文档：" .. itemName .. ">" .. priceLabel .. " TextLabel）") end
		local change = find(item, changeName, "Frame") or find(item, "Change", "Frame")
		local before, after
		if change then
			before = findAny(change, {"Before", "BeforeText", "BeforeLabel", "BeforeValue", "前", "前值", "原"}, "TextLabel") or findAny(change, {"Before", "BeforeText", "BeforeLabel", "BeforeValue", "前", "前值", "原"})
			after = findAny(change, {"After", "AfterText", "AfterLabel", "AfterValue", "后", "后值", "新"}, "TextLabel") or findAny(change, {"After", "AfterText", "AfterLabel", "AfterValue", "后", "后值", "新"})
			if not before or not after then uwarn("[RocketIncremental] 商店商品项缺前后值节点（设计文档：" .. changeName .. ">Before/After TextLabel）") end
		else
			uwarn("[RocketIncremental] 商店商品项缺 Change 容器（设计文档：" .. itemName .. ">" .. changeName .. " Frame）")
		end
		-- 点击商品项本身切换选中（文档：有选中和未选中状态（背景变深），并且互斥）
		if item:IsA("TextButton") or item:IsA("ImageButton") then
			item.MouseButton1Click:Connect(function() selectItem(item, kind) end)
			installPressFeedback(item)
		end
		-- v7.8：数值外显——>=1000 走千分位整数（推力 N），小数值走原小数位（燃料吨）
		local function fmtVal(v)
			if type(v) ~= "number" then return fmtPrice(v) end
			-- 2026-12-01：非“增加金币”的数值统一用普通单位，保留2位小数（不再用千分位）
			return formatUnit(v, 2)
		end
		-- 数据刷新：price=商品价格；before/after=当前型号→下一型号外显数值（燃料吨 / 推力牛）
		-- v7.9：燃料项支持吨后追加燃烧秒（curExtra/nextExtra，如 "45s"），推力项不传保持原样
		local function refresh(curVal, nextVal, priceVal, unit, curExtra, nextExtra)
			local function fmtWith(v, ex)
				local s = string.format("%s%s", fmtVal(v), unit or "")
				if ex and ex ~= "" then s = s .. " / " .. ex end
				return s
			end
			if price then setText(price, priceVal and formatUnit(priceVal, 2) or "MAX") end
			if before then setText(before, fmtWith(curVal, curExtra)) end
			if after then
				if nextVal then setText(after, fmtWith(nextVal, nextExtra))
				else setText(after, "MAX") end
			end
		end
		return { refresh = refresh }
	end
	-- Buy(TextButton) 点击购买当前选中商品（Fuel→"fuel"，Thrust→"rocket"）
	local buyBtn = find(shopPanel, "Buy", "TextButton") or find(shopPanel, "Buy", "ImageButton")
	if buyBtn then
		shopBuy.btn = buyBtn   -- v7.6：注册 Buy 按钮供 updateBuyText 引用（声明前置，闭包安全）
		buyBtn.MouseButton1Click:Connect(function()
			-- 文档商品项名为 Thrust，但服务端购买事件键为 "rocket"（推力即火箭型号），需映射
			local kind = shopSel.currentKind
			if kind == "thrust" then kind = "rocket" end
			kind = kind or "fuel"
			-- v7.6：已达上限直接忽略点击
			if kind == "rocket" then
				if shopData and shopData.nextRocketId == nil then
					notify("Rocket already at max tier", 3, Color3.fromRGB(255, 90, 90))
					return
				end
			else
				local curId = shopData and shopData.fuelId
				if curId and maxFuel and curId >= maxFuel then
					notify("Fuel already at max tier", 3, Color3.fromRGB(255, 90, 90))
					return
				end
			end
			-- 2026-12-01：钱不够时直接给红字提示（之前服务端拒绝但商店里没有任何反馈）
			local price, label
			if shopData then
				if kind == "fuel" then
					price = tonumber(shopData.nextFuelPrice)
					label = shopData.nextFuelId and string.format("Fuel Lv%d", shopData.nextFuelId) or "Fuel"
				else
					price = tonumber(shopData.nextRocketPrice)
					local rid = tonumber(shopData.nextRocketId)
					if rid == 14 then label = "Rocket STS Lv6"
					elseif rid == 15 then label = "Rocket STS Lv7"
					elseif rid and rid <= 5 then label = string.format("Rocket STS Lv%d", rid)
					elseif rid then label = string.format("Rocket SLS Lv%d", rid - 5)
					else label = "Rocket" end
				end
			end
			if price and needMoneyMoney < price and needMoney then
				notify(string.format("Not enough coins: need $%s more for %s", formatUnit(price - needMoneyMoney, 2), label), 2.5, Color3.fromRGB(255, 90, 90))
				return
			end
			BuyEvent:FireServer(kind)
		end)
		installPressFeedback(buyBtn)
	else
		uwarn("[RocketIncremental] 商店缺购买按钮（设计文档：ShopPanel>Buy TextButton），购买不可用")
	end
	-- 商品项绑定（Fuel→燃料秒值+燃料价；Thrust/Trust→推力牛值+火箭价）
	local fuelItem = bindItem("Fuel", "fuel", "Price1", "Change1")
	local thrustItem = bindItem("Thrust", "thrust", "Price2", "Change2")
	if not thrustItem then thrustItem = bindItem("Trust", "thrust", "Price2", "Change2") end   -- 文档别名 Trust 兜底
	-- 默认选中 Fuel
	if shopSel.currentKind == nil then
		for other, meta in pairs(shopItemMeta) do setItemSelected(other, false) end
		if fuelItem then selectItem(find(shopPanel, "Fuel", "TextButton") or find(shopPanel, "Fuel", "ImageButton") or find(shopPanel, "Fuel"), "fuel") end
	end
	-- init 刷新（数据来自服务端广播：price=next*Price；before/after=当前→下一型号外显数值）
	updateShop = function(data)
		if not data then return end
		shopData = data   -- v7.6：缓存 init 数据（fuelId/rocketId），供上限判断与 Buy 文本刷新
		if data.maxFuel then maxFuel = data.maxFuel end
		if data.maxRocket then maxRocket = data.maxRocket end
		-- 2026-12-01：燃料只显示吨数（当前吨→下一档吨），不再混秒；满级时下一档传 nil 显示 MAX
		local burnT = (data.fuelBurnRateKgPerSec or 20) / 1000
		if fuelItem then
			local curT = data.fuelTimeCur and (data.fuelTimeCur * burnT) or nil
			local nextT = data.fuelTimeNext and (data.fuelTimeNext * burnT) or nil
			fuelItem.refresh(curT, nextT, data.nextFuelPrice, " t")
		end
		if thrustItem then thrustItem.refresh((data.thrustCur or 0) * 1e6, (data.thrustNext or 0) * 1e6, data.nextRocketPrice, " N") end
		-- v7.6：init 刷新后同步 Buy 文本（当前选中项已达上限→MAX）
		updateBuyText(shopSel.currentKind == "thrust" and "rocket" or shopSel.currentKind or "fuel")
	end
	-- 初始绑定（无广播时先占位）
	if fuelItem then fuelItem.refresh(nil, nil, nil, " t") end
	if thrustItem then thrustItem.refresh(nil, nil, nil, " N") end
	updateBuyText("fuel")   -- v7.6：初始默认选中 Fuel，Buy 文本先置 "Buy"
end

-- 设计文档（六、UI设计）：RebirthPanel 默认隐藏；LobbyFrame 下 RebirthButton（打开重生 UI 按钮）点击显示面板；
-- 面板内 RebirthButton（确认重生）触发重生、Close（关闭弹窗）隐藏面板。
-- 打开按钮与面板内确认按钮同名，查找时必须排除 RebirthPanel 子树，避免把确认按钮误当打开入口。
rebirthPanel = find(lobby, "RebirthPanel")
if rebirthPanel then rebirthPanel.Visible = false end
if rebirthPanel then rebirthPanel.Visible = false end
-- hookKeepOpen 已移除（同上，避免关闭后被恢复）
-- 重生面板数值刷新（设计文档：Process>Level/LevelUP/FillArea>Fill 进度条 Xscale、Change>Before/After 倍率）
-- 节点缺失时防御跳过，不影响按钮绑定；updateRebirthPanel 由 init / rebirthed 广播驱动
local rebirthLevelText, rebirthLevelUpText, rebirthFill, rebirthBefore, rebirthAfter = nil, nil, nil, nil, nil
local rebirthProcess, rebirthChange = nil, nil
local function updateRebirthPanel(data)
	if not rebirthPanel or not data then return end
	if not rebirthProcess then rebirthProcess = find(rebirthPanel, "Process", "Frame") or find(rebirthPanel, "Process") end
	if not rebirthChange then rebirthChange = find(rebirthPanel, "Change", "Frame") or find(rebirthPanel, "Change") end
	local stage = data.rebirths or 0
	local nextLv = data.rebirthNextLevel
	local expMult = data.rebirthExpMult or 1
	local coinMult = data.rebirthCoinMult or 1
	if rebirthProcess then
		if not rebirthLevelText then
			rebirthLevelText = findAny(rebirthProcess, {"Level", "LevelLabel", "LevelText", "等级"}, "TextLabel")
				or findAny(rebirthProcess, {"Level", "LevelLabel", "LevelText", "等级"})
		end
		if not rebirthLevelUpText then
			rebirthLevelUpText = findAny(rebirthProcess, {"LevelUP", "LevelUp", "LevelExp", "Exp", "经验"}, "TextLabel")
				or findAny(rebirthProcess, {"LevelUP", "LevelUp", "LevelExp", "Exp", "经验"})
		end
		if not rebirthFill then
			local fa = findAny(rebirthProcess, {"FillArea", "FillBg", "FillBG", "Progress"}, "Frame")
				or findAny(rebirthProcess, {"FillArea", "FillBg", "FillBG", "Progress"})
			rebirthFill = fa and (find(fa, "Fill", "Frame") or find(fa, "Fill"))
		end
		-- 文档：Process>Level=当前等级；Process>LevelUP=当前等级/需求等级（跟随等级变化和重生阶段）
		if rebirthLevelText then
			setText(rebirthLevelText, "Lv." .. formatInt(data.level or 1))
		end
		if rebirthLevelUpText then
			if nextLv then
				setText(rebirthLevelUpText, string.format("%s / %s", formatInt(math.min(data.level or 0, nextLv)), formatInt(nextLv)))
			else
				setText(rebirthLevelUpText, "MAX")
			end
		end
		if rebirthFill then
			local p = (nextLv and nextLv > 0) and math.clamp((data.level or 0) / nextLv, 0, 1) or 0
			rebirthFill.Size = UDim2.new(p, 0, 1, 0)   -- 容器不动，只调子填充条 Xscale（与 LevelFill/FuelFill 同规则）
		end
	end
	if rebirthChange then
		if not rebirthBefore then
			rebirthBefore = findAny(rebirthChange, {"Before", "BeforeText", "BeforeLabel", "BeforeValue", "前", "前值", "原"}, "TextLabel")
				or findAny(rebirthChange, {"Before", "BeforeText", "BeforeLabel", "BeforeValue", "前", "前值", "原"})
		end
		if not rebirthAfter then
			rebirthAfter = findAny(rebirthChange, {"After", "AfterText", "AfterLabel", "AfterValue", "后", "后值", "新"}, "TextLabel")
				or findAny(rebirthChange, {"After", "AfterText", "AfterLabel", "AfterValue", "后", "后值", "新"})
		end
		-- 文档：Change>Before/After 显示重生前后倍率（经验和金币都要写清）
		if rebirthBefore then
			setText(rebirthBefore, string.format("Exp x%.2f  Coin x%.2f", expMult, coinMult))
		end
		if rebirthAfter then
			local nextE, nextC = data.rebirthNextExpMult, data.rebirthNextCoinMult
			if nextE or nextC then
				setText(rebirthAfter, string.format("Exp x%.2f  Coin x%.2f", nextE or expMult, nextC or coinMult))
			else
				setText(rebirthAfter, "MAX")
			end
		end
	end
end
if rebirthPanel then
	local rebirthOpenBtn = nil
	local direct = lobby:FindFirstChild("RebirthButton")
	if direct and (direct:IsA("TextButton") or direct:IsA("ImageButton")) then
		rebirthOpenBtn = direct
	else
		-- 在 LobbyFrame 下、RebirthPanel 子树之外查找打开按钮（候选名兼容）
		for _, child in ipairs(lobby:GetChildren()) do
			if child ~= rebirthPanel and not rebirthOpenBtn then
				for _, name in ipairs({"RebirthButton", "RebirthOpen", "OpenRebirth", "重生", "重生按钮", "Rebirth"}) do
					local o = find(child, name, "TextButton") or find(child, name, "ImageButton")
					if o then rebirthOpenBtn = o break end
				end
			end
		end
	end
	if rebirthOpenBtn then
		rebirthOpenBtn.MouseButton1Click:Connect(function()
			if rebirthPanel.Visible then
				closePanel(rebirthPanel)
			else
				rebirthPanel.Visible = true
				if shopPanel then closePanel(shopPanel) end   -- 弹窗互斥：打开重生时关闭商店
			end
		end)
		installPressFeedback(rebirthOpenBtn)
	else
		uwarn("[RocketIncremental] 未找到打开重生弹窗的按钮（设计文档：LobbyFrame>RebirthButton；RebirthPanel 将无法打开）")
	end
	-- 确认重生按钮（设计文档：RebirthPanel>Rebirth TextButton；兜底 RebirthButton 兼容旧版）
	local doRebirth = find(rebirthPanel, "Rebirth", "TextButton") or find(rebirthPanel, "Rebirth", "ImageButton")
		or find(rebirthPanel, "RebirthButton", "TextButton") or find(rebirthPanel, "RebirthButton", "ImageButton")
	if doRebirth then
		doRebirth.MouseButton1Click:Connect(function()
			BuyEvent:FireServer("rebirth")
			if rebirthPanel then closePanel(rebirthPanel) end   -- v7.6：重生后关闭弹窗（主动关闭豁免恢复）
		end)
		installPressFeedback(doRebirth)
	else
		uwarn("[RocketIncremental] 未找到重生确认按钮（设计文档：RebirthPanel>Rebirth/RebirthButton）")
	end
	-- 关闭重生弹窗按钮（设计文档：RebirthPanel>Close）
	local rebirthClose = find(rebirthPanel, "Close", "TextButton") or find(rebirthPanel, "Close", "ImageButton")
		or find(rebirthPanel, "CloseButton", "TextButton") or find(rebirthPanel, "CloseButton", "ImageButton")
	if rebirthClose then
		rebirthClose.MouseButton1Click:Connect(function() if rebirthPanel then closePanel(rebirthPanel) end end)   -- v7.6：主动关闭豁免恢复
		installPressFeedback(rebirthClose)
	end
end

-- ---------- AUTO 自动飞行 ----------
-- v4 修复：AUTO 按钮可能挂在 UI 根级（game.StarterGui.UI.AUTO）而非 LobbyFrame 下，
-- find(lobby) 找不到时兜底扫 UI 根（别名 AUTO/Auto/自动），否则 AUTO 功能完全失效
-- v5：AUTO 按钮查找 —— v4 修复：AUTO 按钮可能挂在 UI 根级（game.StarterGui.UI.AUTO）而非 LobbyFrame 下，
-- find(lobby) 找不到时兜底扫 UI 根（别名 AUTO/Auto/自动），否则 AUTO 功能完全失效
autoBtn = find(lobby, "AUTO", "TextButton") or find(lobby, "AUTO", "ImageButton")
	or findAny(root, {"AUTO", "Auto", "自动", "AutoButton", "AutoFly", "Auto Flight", "自动飞行"}, "TextButton")
	or findAny(root, {"AUTO", "Auto", "自动", "AutoButton", "AutoFly", "Auto Flight", "自动飞行"}, "ImageButton")
if not autoBtn then
	uwarn("[RocketIncremental] AUTO button not found (candidates: AUTO/Auto/自动/AutoButton/AutoFly/Auto Flight/自动飞行; location: LobbyFrame or UI root), AUTO disabled")
end

-- 定位玩家自己的火箭：按 RocketId（型号号，越大越新）取最高；同型号只有一枚
local function findMyRocket()
	local best, bestScore = nil, -1
	for _, c in ipairs(workspace:GetDescendants()) do
		if c:IsA("Model") and c:GetAttribute("OwnerUserId") == player.UserId
			and c:GetAttribute("RocketBackground") ~= true then
			local id = tonumber(c:GetAttribute("RocketId")) or 0
			if id > bestScore then
				best, bestScore = c, id
			end
		end
	end
	return best
end

-- 自动走到火箭旁（水平偏移 4 studs；12 秒超时；AUTO 关闭立即打断行走）
local function autoWalkTo(rocket)
	local char = player.Character
	if not char or not rocket then return true end
	local hum = char:FindFirstChildOfClass("Humanoid")
	local hrp = char:FindFirstChild("HumanoidRootPart")
	if not hum or not hrp then return true end
	autoMoving = true   -- v5：自动行走期间标记，玩家移动监听（InputBegan）跳过 MoveTo 阶段
	local rp = rocket:GetPivot().Position
	local target = Vector3.new(rp.X + 4, hrp.Position.Y, rp.Z + 4)
	hum:MoveTo(target)
	local deadline = os.clock() + 12
	while autoOn and os.clock() < deadline do
		local cp = hrp.Position
		local d = (Vector3.new(cp.X - target.X, 0, cp.Z - target.Z)).Magnitude
		if d < 5 then break end
		task.wait(0.2)
	end
	hum:MoveTo(hrp.Position)   -- 停止自动行走（防继续漂移）
	autoMoving = false
	return autoOn
end

-- 自动登机：FireServer 请求登机；机库火箭会先搬运到发射台（moving），失败则每 1.5s 重试，
-- 直到 boarding 广播置 autoReady（v5：服务端未支持自动登机时回退为等玩家手动登机）
local function autoBoard(rocket)
	if not AutoBoardEvent then
		while autoOn and not autoReady do task.wait(0.2) end
		return autoOn
	end
	local tries = 0
	while autoOn and not autoReady and tries < 40 do
		AutoBoardEvent:FireServer(rocket)
		tries = tries + 1
		task.wait(1.5)
	end
	return autoOn
end

-- v5.1：AUTO 模拟点击发射按钮
-- v-next 修复：不再走「按下(beginHoldCharge) → 松手(releaseCharge)」这条链。实测自动流程里
-- 状态机很容易被打断（boardActive / charging / autoClicking 任一不符就直接 return），
-- 表现就是「AUTO 上船后没有点火、看不到倒计时、也没有预喷特效，几秒后却飞了」。
-- 现在直接调用 startIgnition()——和玩家点一下 broost 之后进入的是同一个函数
-- （countdown 5→1 文本 + PlayerGui.RocketIgniting 属性 + countdownTask 归零起飞），行为完全一致。
local function clickBroost()
	if launched then return end
	if not boardActive then
		if autoReady then
			-- 兜底：已收到 boarding 广播（autoReady=true）但 boardActive 被别处清掉
			boardActive = true
			uwarn("[RocketIncremental] AUTO: boardActive 丢失，已按已登机处理")
		else
			uwarn("[RocketIncremental] AUTO: 未登机，跳过点火")
			return
		end
	end
	if ignitionOn then return end
	if not countdown then
		uwarn("[RocketIncremental] AUTO: 未找到 CountdownLabel（不影响起飞，但界面上看不到倒计时数字）")
	end
	autoClicking = true
	startIgnition()
	autoClicking = false
	uwarn("[RocketIncremental] AUTO: 已启动点火倒计时 5→1")
end

-- v5：AUTO 全自动循环 —— 走到火箭旁 → 自动登机 → 模拟点击发射按钮（正常点火倒计时 5→1）→ 倒计时满自动起飞 → 飞行结束 → 循环，
-- 直到玩家手动操作（移动/跳跃/取消登机/蓄力）或再次点击 AUTO 关闭
local function autoFlyLoop()
	while autoOn do
		autoReady = false   -- 每轮清标志，防上轮残留导致误判已登机
		-- 1) 等回到大厅（未在登机/飞行中）
		while autoOn and (boardActive or M.flyingState) do
			task.wait(0.2)
		end
		if not autoOn then break end
		-- 2) 定位自己的火箭（等生成，最长 25 秒）
		local rocket = findMyRocket()
		local w = 0
		while autoOn and not rocket and w < 50 do
			task.wait(0.5)
			w = w + 1
			rocket = findMyRocket()
		end
		if not rocket then
			uwarn("[RocketIncremental] AUTO: 未找到你的火箭，本轮停止")
			break
		end
		-- 3) 自动走到火箭旁
		if not autoWalkTo(rocket) then break end
		-- 4) 请求登机（含机库搬运等待）
		if not autoBoard(rocket) then break end
		if not autoOn or not autoReady then break end
		-- 5) 模拟点击发射按钮（完整点击回调链：按下蓄力+松手启动点火倒计时），倒计时 5→1 归零自动起飞
		resetLaunchState()
		clickBroost()
		-- 6) 等倒计时走完（launched=true）再等飞行结束。
		-- v-next 修复：旧代码点完火立刻判 M.flyingState——倒计时期间它还是 false，
		-- 于是循环瞬间结束、直接 setState("lobby")，把登机界面（含倒计时）切掉了，
		-- 表现就是"AUTO 刚进倒计时界面就没了，5 秒后火箭自己飞了"。
		local waitDeadline = os.clock() + (CHARGE_SECONDS + 5)
		while autoOn and not launched and os.clock() < waitDeadline do
			task.wait(0.1)
		end
		while M.flyingState and autoOn do
			task.wait(0.1)
		end
		if not autoOn then break end
		autoReady = false
		setState("lobby")
		task.wait(0.5)   -- 给结算/回大厅一点缓冲
	end
	setAutoOn(false)   -- 循环退出（取消/手动操控/异常）时同步 UI
end

if autoBtn then
	installPressFeedback(autoBtn)
	if autoBtn:IsA("TextButton") then
		autoBaseText = autoBtn.Text
	elseif autoBtn:IsA("ImageButton") then
		local lbl = autoBtn:FindFirstChildOfClass("TextLabel")
		autoBaseText = (lbl and lbl.Text ~= "" and lbl.Text) or "AUTO"
	end
	autoBtn.MouseButton1Click:Connect(function()
		if not autoOn then
			setAutoOn(true)
			uwarn("[RocketIncremental] AUTO enabled")
			task.spawn(autoFlyLoop)
		else
			setAutoOn(false)
			uwarn("[RocketIncremental] AUTO disabled")
		end
	end)
end

-- ---------- 常驻 UI 更新 ----------
-- (v5.5) setText 定义已提前到文件头部（refreshSubSpeed 依赖），此处不再重复定义

-- 保留两位小数：round(x*100+0.5)/100（与服务端结算/收益口径一致）
local function round2(x)
	return math.floor((x or 0) * 100 + 0.5) / 100
end
-- 高度显示：米为默认单位（整数+千分位），达到 1,000,000m 后改千米（2位小数+千分位）
local function fmtHeight(km)
	km = km or 0
	local m = km * 1000
	if m >= 1e6 then
		return formatDec(km, 2) .. " km"
	end
	return formatInt(math.floor(m + 0.5)) .. " m"
end
-- 高度只显示单一单位，不再附带括号/studs
local function fmtHeightBoth(km, studs, velStuds)
	return fmtHeight(km)
end

local function updateMoney(m)
	setText(moneyLabel, formatUnit(m or 0, 2))   -- 2026-12-01：普通货币单位保留2位小数
end

local function updateLevel(level, exp, need)
	setText(levelText, "Lv." .. formatInt(level))
	-- 设计文档：LevelFillArea 为背景/裁剪容器，不调其尺寸；只调其子节点 LevelFill 的 Xscale 0-1
	if levelFill then
		local p = (need and need > 0) and math.clamp(exp / need, 0, 1) or 0
		levelFill.Size = UDim2.new(p, 0, 1, 0)
	end
	-- v3.5：经验条文字两位小数（round2 口径与服务端实时到账一致，不再 floor 取整）
	-- v9.31：经验/需求值千分位逗号分隔
	if levelExp then setText(levelExp, string.format("%s / %s", formatUnit(round2(exp or 0), 2), formatUnit(round2(need or 0), 2))) end
end

-- 燃料倒计时（设计文档）：FuelArea 为背景/裁剪容器，不调其尺寸；只调其子节点 FuelFill 的 Yscale 0-1；Time 文本不加秒单位
local function updateFuel(total, left)
	local p = (total and total > 0) and math.clamp((left or 0) / total, 0, 1) or 0
	if fuelFill then fuelFill.Size = UDim2.new(1, 0, p, 0) end
	if fuelTimeLabel then setText(fuelTimeLabel, formatDec(math.max(0, left or 0), 2) .. "s") end
end

-- v6.26：进度条分母不再每帧硬编码 400——初值对齐 Config.worldBestHeight=400，
--       飞行中由服务端 worldBest 广播覆盖（世界纪录突破时同步扩大），避免破纪录后游标提前满格
local hudRangeH = 400
-- 高度/纪录不设显示上限（v7 曾截断到 400km，已按用户要求移除；进度条分母由 worldBest 广播覆盖）
local function heightColor(h)
	local t = math.clamp((tonumber(h) or 0) / 400, 0, 1)
	local a = Color3.fromRGB(255, 255, 255)
	local b = Color3.fromRGB(255, 230, 80)
	local c = Color3.fromRGB(255, 80, 60)
	if t < 0.5 then
		return a:Lerp(b, t / 0.5)
	end
	return b:Lerp(c, (t - 0.5) / 0.5)
end

local function updateHeight(current, best)
	current = current or 0
	best = best or 0
	-- v45（用户拍板）：按 5 个阶段均分映射，Y.Scale 直接给；**不钳制**，超出范围就正常溢出到条外
	-- （只改 Y 的 Scale，X 的 scale/offset 与 Y 的 offset 全部保留不动）
	if playerImg then
		local pos = playerImg.Position
		playerImg.Position = UDim2.new(pos.X.Scale, pos.X.Offset, hTopY + heightToScale(current), pos.Y.Offset)
	end
	if bestLine then
		local pos = bestLine.Position
		bestLine.Position = UDim2.new(pos.X.Scale, pos.X.Offset, bTopY + heightToScale(best), pos.Y.Offset)
	end
	-- 字体颜色跟随高度：0km → 白，中点 → 黄，400km → 红
	if hudCurH then hudCurH.TextColor3 = heightColor(current) end
	if hudMaxH then hudMaxH.TextColor3 = heightColor(displayWorldBest or best) end
end

local function updateShopButtons()
	-- 刷新商店按钮可用状态（简化：当前未装备的下一档可买）
	-- 无列表 UI 时跳过
end

-- NeedMoney：始终推荐买火箭（SLS 新型号/下一档），不推荐燃料/推力升级，不推荐 STS6/7
local function rocketItemName(id)
	if id == 14 then return "Rocket STS Lv6" end
	if id == 15 then return "Rocket STS Lv7" end
	if id <= 5 then return string.format("Rocket STS Lv%d", id) end
	return string.format("Rocket SLS Lv%d", id - 5)
end
local function updateNeedMoney()
	if not needMoney then return end
	if needMoneyFlashText and os.clock() < needMoneyFlashUntil then
		needMoney.Text = needMoneyFlashText
		needMoney.TextColor3 = needMoneyFlashColor or Color3.fromRGB(255, 90, 90)
		needMoney.TextStrokeTransparency = 0
		needMoney.TextStrokeColor3 = Color3.fromRGB(0, 0, 0)
		return
	end
	local data = needMoneyData or shopData
	local money = (needMoneyMoney or 0) + (currentRunCoin or 0)
	if not data then
		needMoney.Text = ""
		return
	end
	local candidates = {}
	local function addCandidate(p, n)
		p = tonumber(p)
		if p and p > 0 then table.insert(candidates, { price = p, name = n }) end
	end
	-- 所有花钱项都要进候选，按价格从低到高；只排除 STS6/7（14/15）这两个老火箭重叠型号
	local fn = tonumber(data.nextFuelId)
	if fn and tonumber(data.nextFuelPrice) then
		addCandidate(data.nextFuelPrice, string.format("Fuel Lv%d", fn))
	end
	local nr = tonumber(data.nextRocketId)
	if nr and nr ~= 14 and nr ~= 15 then
		addCandidate(data.nextRocketPrice, rocketItemName(nr))
	end
	-- 新火箭线：未买 SLS → SLS 新型号；已买 → SLS 下一档
	if not data.ownSls then
		addCandidate(data.slsTypePrice, "Rocket SLS (new model)")
	elseif tonumber(data.nextSlsId) then
		local nid = tonumber(data.nextSlsId)
		addCandidate(data.nextSlsPrice, rocketItemName(nid))
	end
	-- 用户要求：只显示一项，按价格从低到高排队；买完后下一项自然接上
	table.sort(candidates, function(a, b) return a.price < b.price end)
	local parts = {}
	local price, itemName
	if candidates[1] then
		price = candidates[1].price
		itemName = candidates[1].name
	end
	local affordable = false
	if price and price > 0 then
		local need = math.max(0, price - money)
		affordable = need <= 0
		if affordable then
			parts[#parts + 1] = string.format("You can buy %s", itemName)
		else
			parts[#parts + 1] = string.format("Need $%s more to buy %s", formatUnit(need, 2), itemName)
		end
	end
	if data.rebirthNextLevel and needMoneyLevel >= data.rebirthNextLevel then
		parts[#parts + 1] = "Rebirth ready"
	end
	needMoney.RichText = false
	needMoney.Text = table.concat(parts, "  |  ")
	if price and price > 0 then
		local green = Color3.fromRGB(80, 255, 120)
		local gold = Color3.fromRGB(255, 200, 60)
		needMoney.TextColor3 = affordable and green or gold
		needMoney.TextStrokeTransparency = 0
		needMoney.TextStrokeColor3 = Color3.fromRGB(0, 0, 0)
	else
		needMoney.TextColor3 = needMoneyBaseColor or Color3.fromRGB(255, 255, 255)
		needMoney.TextStrokeTransparency = 1
	end
end
-- 2026-11-30：实时跟随当前金币（每 0.25s 重算一次还差多少）
task.spawn(function()
	while true do
		task.wait(0.25)
		pcall(updateNeedMoney)
	end
end)

-- ---------- 服务端广播 ----------
-- 声明放回调之前：OnClientEvent 闭包才能读到同一局部变量（此前声明在脚本末尾，
-- 回调内赋值的是全局，导致"未收到 init 补发"永远误报）
local receivedAny = false
local hudAccelSm = nil   -- v6.36：客户端显示层加速度低通缓存——服务端已平滑的 accelMs 到渲染
-- 仍可能因帧率/网络抖动闪跳，显示端再叠一层低通，数字平滑滑动不闪（突变仍即时跟随）
local lastRebirthExpMult = 1   -- v6.31：缓存 init 广播的重生经验倍率，供 MultiplierLabel 第二行显示

-- ---------- 世界空间飘字（撞击金币 / 燃料时间，锚在命中点） ----------
local TweenService = game:GetService("TweenService")
local function spawnWorldPopup(pos, text, color)
	local anchor, temp
	if typeof(pos) == "Vector3" then
		temp = Instance.new("Part")
		temp.Name = "WorldPopupAnchor"
		temp.Anchored = true
		temp.CanCollide = false
		temp.CanTouch = false
		temp.Transparency = 1
		temp.Size = Vector3.new(0.2, 0.2, 0.2)
		temp.Position = pos
		temp.Parent = workspace
		anchor = temp
	elseif typeof(pos) == "Instance" then
		anchor = pos
	else
		local rk = M.followRocket
		anchor = rk and rk.PrimaryPart
		if not anchor and rk then
			for _, d in ipairs(rk:GetDescendants()) do
				if d:IsA("BasePart") then anchor = d; break end
			end
		end
	end
	if not anchor then return end
	local bb = Instance.new("BillboardGui")
	bb.Name = "WorldPopup"
	bb.Adornee = anchor
	bb.Size = UDim2.fromOffset(190, 46)
	bb.StudsOffset = Vector3.new(math.random(-4, 4), 4, math.random(-2, 2))
	bb.AlwaysOnTop = true
	bb.MaxDistance = 600
	bb.Parent = workspace
	local lbl = Instance.new("TextLabel")
	lbl.Size = UDim2.fromScale(1, 1)
	lbl.BackgroundTransparency = 1
	lbl.Text = text
	lbl.TextColor3 = color or Color3.fromRGB(255, 210, 70)
	lbl.Font = Enum.Font.GothamBold
	lbl.TextScaled = true
	lbl.TextStrokeTransparency = 0.25
	lbl.Parent = bb
	local start = bb.StudsOffset
	TweenService:Create(bb, TweenInfo.new(0.85, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
		StudsOffset = start + Vector3.new(0, 10, 0),
	}):Play()
	TweenService:Create(lbl, TweenInfo.new(0.85, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
		TextTransparency = 1,
		TextStrokeTransparency = 1,
	}):Play()
	task.delay(0.9, function()
		if bb and bb.Parent then bb:Destroy() end
		if temp and temp.Parent then temp:Destroy() end
	end)
end
local function spawnCoinPopup(amount, pos)
	spawnWorldPopup(pos, "+" .. formatInt(amount or 1), Color3.fromRGB(255, 210, 70))
end
local function spawnFuelPopup(pos, seconds)
	spawnWorldPopup(pos, "+" .. formatDec(seconds or 0, 2) .. "s fuel", Color3.fromRGB(120, 220, 255))
end

NotifyEvent.OnClientEvent:Connect(function(data)
	receivedAny = true
	local t = data.type
	if t == "init" then
		lastRebirthExpMult = data.rebirthExpMult or 1
		updateMoney(data.money)
		updateLevel(data.level, data.exp, data.levelNeed)
		displayWorldBest = data.bestHeight or 0
		if hudMaxH then setText(hudMaxH, "Max " .. fmtHeight(displayWorldBest)) end
		updateHeight(0, data.bestHeight)
		updateShopButtons()
		if updateShop then updateShop(data) end   -- v6.30：刷新商店商品选择/价格（Fuel/Trust）
		needMoneyData = data
		needMoneyMoney = data.money or 0
		currentRunCoin = 0
		needMoneyLevel = data.level or 1
		updateNeedMoney()
		updateRebirthPanel(data)   -- v6.31：init 也刷新重生面板（打开前先就绪，避免文本默认）
		if data.launchMin and data.launchMax then
			launchMin = data.launchMin
			launchMax = data.launchMax
			resetChargeState()
		end
		-- v7.x：发射倒计时与蓄力节奏（经 init 广播从 Config 下发，参照 launchCoeff* 覆盖方式；默认 5s/100tick）
		if data.launchCountdownSeconds and data.launchCountdownSeconds > 0 then
			CHARGE_SECONDS = data.launchCountdownSeconds
		end
		if data.launchChargeTicks and data.launchChargeTicks > 0 then
			CHARGE_TICKS = data.launchChargeTicks
		end
	elseif t == "money" then
		updateMoney(data.money)
		needMoneyMoney = data.money or 0
		currentRunCoin = 0
		updateNeedMoney()
	elseif t == "flying_start" then
		curScaleStudsPerKm = data.scaleStudsPerKm or curScaleStudsPerKm   -- studs↔m 换算以服务端下发 scale 为准
		-- v45：服务端下发的 5 阶段高度覆盖默认值（高度条均分映射用）
		if type(data.stageHeights) == "table" and #data.stageHeights > 0 then STAGE_H = data.stageHeights end
		flightConfirmed = true   -- v3 修复：起飞确认（收到 flying_start 即视为服务端确认起飞）
		currentRunCoin = 0
		setState("flying")       -- v-next：以服务端确认时刻为准切飞行 HUD（倒计时结束后才切）
		displayWorldBest = data.bestHeight or 0
		hudRangeH = math.max(hudRangeH, data.worldBest or 0)   -- v6.26：进度条分母同步世界纪录（不设上限）
		setText(hudMaxH, "Max " .. fmtHeight(displayWorldBest))
		if hudMaxH then hudMaxH.TextColor3 = heightColor(displayWorldBest) end
		-- v6.31：MultiplierLabel 拆两行——第一行等级倍率（等级提供），第二行重生倍率（重生提供）
		-- v9.31：倍率千分位逗号分隔
		setText(hudMult, string.format("Level x%s\nRebirth x%s", formatDec(data.mult or 1, 2), formatDec(lastRebirthExpMult or 1, 2)))
		setText(hudCurH, fmtHeightBoth(0, 0))
		setText(hudCurS, "0.00 m/s")
		hudAccelSm = nil   -- v6.36：起飞重置显示层低通缓存
		setText(hudAddS, "+0.00 m/s²")
		setText(hudAddM, "+0")
		updateFuel(data.fuelTotal or 0, data.fuelTotal or 0)   -- v3：起飞时燃料满
		M.flyingState = true
		-- v3：相机已随 boarding 跟随火箭，飞行中保持同一视角（不额外运镜）
	elseif t == "flyers" then
		-- v45（用户拍板）：其他玩家在高度条上的头像与位置（自己由 updateHeight 驱动，不重复）
		syncFlyers(data.list)
	elseif t == "hud" then
		setText(hudCurH, fmtHeightBoth(data.height, data.heightStuds, data.realSpeedStuds))   -- v6.24：studs 后追加真实速度 studs/s
		setText(hudCurS, string.format("%s m/s", formatDec(data.speedMs, 2)))
		-- v6.36：显示层加速度低通——服务端 accelMs 已强平滑，但帧率/网络抖动仍会闪跳；
		-- 客户端再叠 α=0.3 低通，数字平滑滑动；|差值|>25 m/s² 视为真实突变（起步/结算/撞障碍）
		-- 直接跟随，防大跳滞后。hudAddS 文本只随平滑值变化，不再每帧抖字。
		local rawA = data.accelMs or 0
		local dispA = hudAccelSm
		if dispA == nil then dispA = rawA end
		dispA = dispA + 0.3 * (rawA - dispA)
		if math.abs(rawA - dispA) > 25 then dispA = rawA end
		hudAccelSm = dispA
		setText(hudAddS, string.format("%s m/s²", dispA >= 0 and ("+" .. formatDec(dispA, 2)) or ("-" .. formatDec(math.abs(dispA), 2))))
		-- v9：飞行中 AddMoney 只记录应得累计（data.coin），不实时入账 money；结算时才一次性入账显示
		-- v9.7：双段显示——前段 +当前收益（当前高度累计应得 data.coin，单调递增不来回闪烁），后段 ×当前倍率（coinMult）
		-- v9.31：收益与倍率千分位逗号分隔
		setText(hudAddM, string.format("+%s ×%s", formatInt(data.coin or 0), formatDec(data.coinMult or 1, 2)))
		currentRunCoin = data.coin or 0
		updateLevel(data.level or 0, data.levelExp or 0, data.levelNeed or 0)
		if data.level and data.level ~= needMoneyLevel then
			needMoneyLevel = data.level
			updateNeedMoney()
		end
		updateFuel(data.fuelTotal or 0, data.fuelLeft or 0)   -- v3：剩余燃料实时更新
		hudRangeH = math.max(hudRangeH, data.worldBest or 0)   -- v6.26：世界纪录突破时进度条分母同步扩大（不设上限）
		if data.bestHeight and data.bestHeight > displayWorldBest then
			displayWorldBest = data.bestHeight
			setText(hudMaxH, "Max " .. fmtHeight(displayWorldBest))
		end
		updateHeight(data.height, data.bestHeight or 0)
	elseif t == "fueltank" then
		-- vFueltank2：命中燃料罐 → 即时刷新燃料条（服务端 hud 广播也会刷新，此处立即反馈）+ 弹出 "+Xs 燃料" 提示
		-- vFueltank4：服务端 fueltank 事件同时下发 fuelTime / fuelTotal，旧代码只读 fuelTotal → 拿到 nil 当成 0 总量，燃料条被清空
		updateFuel(data.fuelTotal or data.fuelTime or 0, data.fuelLeft or 0)
		local amt = data.amount or 0
		-- 2026-12-01：命中点世界飘字（英文），不再用 HUD 静态行
		spawnFuelPopup(data.pos, amt)
	elseif t == "hit" then
		if data.hp then rsOnHit() end
		-- v5.3 修复：原 setText(hudCurS,"碰撞减速!") 会被每帧 hud 广播覆盖（hud 每帧重写速度值），
		--       减速文字几乎不可见；改为全部走 SubSpeed 多行扣速显示，与减速数值合并为一行
		-- v5.4：loss 原为服务端内部 studs/s，与 HUD speedMs(m/s) 口径不一致 → 服务端新增
		--       reductionMs（studs/s→m/s 同口径）；此处优先用该值，旧值兜底换算
		local lossMs = data.reductionMs
		-- 兜底换算按起飞时下发的 scaleStudsPerKm（studs/s→m/s ×(1000/scale)）
		if lossMs == nil then lossMs = (data.reduction or 0) * (1000 / curScaleStudsPerKm) end
		-- v6.1 修复：写入前确保 SubSpeed 已挂到当前 flying 容器（防 UI 晚加载 / Label 被误删导致无父级、界面无文字）
		if subSpeed and (not subSpeed.Parent or (flying and subSpeed.Parent ~= flying)) then
			local found = findAny(flying, {"SpeedLossLabel", "SubjectSpeed", "SubSpeed", "SpeedLoss", "SubLabel", "扣速"}, "TextLabel")
			subSpeed = found or subSpeed
			if subSpeed and not subSpeed.Parent and flying then subSpeed.Parent = flying end
		end
		if lossMs > 0 then
			-- v9.31：扣速千分位逗号分隔
			pushSubSpeed(string.format("-%s m/s", formatDec(lossMs, 2)))
		else
			pushSubSpeed("Speed loss!")
		end
	elseif t == "turbulence" then
		-- vFix：软碰撞（撞云）正常扣速——服务端已随事件推送 reductionMs，此处与 hit 分支同口径显示减速量；
		-- 保留 v46 的 Turbulence 兜底文字（旧服务端未带数值时仍显示气流提示）
		if subSpeed and (not subSpeed.Parent or (flying and subSpeed.Parent ~= flying)) then
			local found = findAny(flying, {"SpeedLossLabel", "SubjectSpeed", "SubSpeed", "SpeedLoss", "SubLabel", "扣速"}, "TextLabel")
			subSpeed = found or subSpeed
			if subSpeed and not subSpeed.Parent and flying then subSpeed.Parent = flying end
		end
		local lossMs = data.reductionMs
		if lossMs == nil then lossMs = (data.reduction or 0) * (1000 / curScaleStudsPerKm) end
		if lossMs and lossMs > 0 then
			pushSubSpeed(string.format("-%s m/s", formatDec(lossMs, 2)))
		else
			pushSubSpeed("Turbulence")
		end
	elseif t == "obstacle_money" then
		-- 2026-12-01：命中点世界飘字，金币用千分位逗号；设计里的静态 ObstacleMoney 行已移除
		spawnCoinPopup(data.amount or 1, data.pos)
	elseif t == "need_rocket" then
		setText(hudAddM, string.format("Next stage needs rocket tier %d", data.need))
		task.delay(3, function() setText(hudAddM, "") end)
	elseif t == "settle" then
		flightConfirmed = true   -- v3 修复：结算广播也视为确认（迟到确认不再触发回退）
		-- 2026-11-29：只要还没传送回去就保持飞行状态（坠落期间 FlyingFrame 不切大厅）
		boardActive = false   -- v3 复查：结算后清除登机标志
		if M.followRocket and type(M.destroyVisualProxy) == "function" then M.destroyVisualProxy(M.followRocket) end   -- v45：Flight 未就绪时不再抛 nil 中断结算后续更新
		if type(M.stopCameraFollow) == "function" then
			-- 2026-11-29：结算后先让火箭自由坠落（相机继续跟随），等角色被传送（位置跳变）
			-- 或超过 fallSeconds+1.5 后再切回角色视角；不黑屏、不冻结
			local fallS = tonumber(data.fallSeconds) or 1.8
			if (tonumber(data.fallSeconds) or 0) > 0 and type(M.startDriveFall) == "function" then
				-- 旧流程：结算后独立坠落一段
				M.startDriveFall(data.fallAccelStuds or 10)
			elseif type(M.stopDriveKeepCamera) == "function" then
				-- 2026-11-30：新流程坠落已在飞行阶段完成，结算即停驱动/传送
				M.stopDriveKeepCamera()
			end
			task.spawn(function()
				-- 2026-11-30：坠落期间角色焊接在火箭上会跟着下降，旧的 30 studs 跳变检测会把坠落误判成传送，
				-- 导致 UI/相机提前切大厅。改为等满 fallSeconds（服务端坠完才传送）再切。
				task.wait(fallS + 0.1)
				if type(M.stopDriveKeepCamera) == "function" then M.stopDriveKeepCamera() end
				if type(M.stopCameraFollow) == "function" then M.stopCameraFollow(true) end
				-- 传送完成、视角切回角色后才真正回大厅
				M.flyingState = false
				setState("lobby")
			end)
		else
			forceRestoreCamera()
			M.flyingState = false
			setState("lobby")
		end
		updateMoney(data.money)
		-- 2026-11-30：结算后立刻用新金币重算所需金额（此前要等下一条 money 广播）
		if data.money then needMoneyMoney = data.money end
		updateNeedMoney()
		updateLevel(data.level, data.levelExp, data.levelNeed)
		updateHeight(data.height, data.bestHeight)
		-- 2026-11-29：结算不再在 AddMoney 里写“+X coins”，飞行结束直接清空
		setText(hudAddM, "")
		clearSubSpeed()   -- v5.3：结算清空扣速行，随 FlyingFrame 一并隐藏
		clearObstacleMoney()   -- v6.31：结算清空撞击加币行
	elseif t == "deboarded" then
		-- 服务端确认脱离（飞行中/登机中）：恢复默认相机并回大厅
		deboardLocally()
	elseif t == "rebirthed" then
		-- 重生成功：等级/经验已重置，刷新常驻等级/经验显示与重生面板（货币不变）
		updateLevel(data.level or 1, data.exp or 0, data.levelNeed)
		updateRebirthPanel(data)
		if levelExp then
			-- v9.31：重生倍率千分位逗号分隔
			setText(levelExp, string.format("Rebirthed: Exp x%s | Coins x%s", formatDec(data.expMult or 1, 2), formatDec(data.coinMult or 1, 2)))
			task.delay(3, function() updateLevel(data.level or 1, data.exp or 0, data.levelNeed) end)
		end
	elseif t == "boarding" then
		-- 登机：服务端监听到 Rocket 交互后转发；附带 rocket 供相机跟随
		-- 问题3：登机即进入可起飞界面（蓄力/点火/倒计时），重置上一轮状态
		-- v7.4：随登机通知接收 Config.cameraZoom 四值（正常/火箭缩放范围），先存后切相机
		if type(data.zoom) == "table" then M._zoomCfg = data.zoom end
		M.flyingState = false
		resetLaunchState()
		setState("boarding")
		M.followRocket = data.rocket
		rsBuild(data.rocket)
		-- v28.11 登机相机防御：Flight 未装配/未注册时不再崩（定位后保留，作为装配体检）
		-- v45：Flight 模块可能还在加载（它内部会等 RocketVisualEvent，最多 10s），
		-- 这时登机拿不到 startCameraFollow → 相机不跟随。改成“稍后重试”，拿到再接管。
		if type(M.startCameraFollow) == "function" then
			M.startCameraFollow()   -- v3：登机即相机围绕火箭跟随（飞行中保持同一视角）
		else
			task.spawn(function()
				for _ = 1, 120 do
					if type(M.startCameraFollow) == "function" then
						M.startCameraFollow()
						return
					end
					if not boardActive and not M.flyingState then return end
					task.wait(0.1)
				end
			end)
		end
		boardActive = true   -- v3 复查：登机成功
		autoReady = true     -- v3 复查：AUTO 等待登机完成
	elseif t == "board_fail" then
		-- 登机被拒（火箭归属不匹配）：仅短暂提示，不切换界面
		-- 已经在登机/飞行中时收到旧/迟到的拒绝广播不能拆相机（否则飞行中相机回到角色，用户看到的“相机原地不动/距离不对”）
		if not boardActive and not M.flyingState then
			boardActive = false
			M.followRocket = nil
		end
		if not autoOn then   -- v5：AUTO 重试期间（机库搬运/状态未就绪）不刷提示行，防刷屏
			setText(hudAddM, data.reason or "Cannot board")
			task.delay(2, function() setText(hudAddM, "") end)
		end
		uwarn("[RocketIncremental] Board rejected: " .. tostring(data.reason or "unknown reason"))   -- 控制台观察点④
	elseif t == "moving" then
		-- LaunchSite：机库交互触发搬运（服务端驱动，火箭 10 秒移动到发射台）
		flightConfirmed = true   -- 视为服务端已响应（防 init 重试误判）
		setText(hudAddM, data.msg or "Moving rocket...")
		task.delay(10.5, function() setText(hudAddM, "") end)
		uwarn("[RocketIncremental] [LaunchSite] " .. tostring(data.msg or "moving rocket"))
	elseif t == "moved" then
		-- LaunchSite：搬运完成，火箭已到发射台（等待玩家在发射台交互登机）
		setText(hudAddM, data.msg or "Rocket arrived at launch pad")
		task.delay(2.5, function() setText(hudAddM, "") end)
		uwarn("[RocketIncremental] [LaunchSite] " .. tostring(data.msg or "rocket arrived at launch pad"))
	elseif t == "log" then
		flightConfirmed = true   -- v3 修复：任意服务端 log 广播也视为确认（服务端已正常响应）
		-- 2026-12-01：所有服务端交互反馈统一显示到顶部 NeedMoney 通知栏，几秒后自动恢复所需金额
		if data.msg then
			local msg = tostring(data.msg)
			local asciiOnly = true
			for i = 1, #msg do
				if string.byte(msg, i) > 127 then asciiOnly = false; break end
			end
			if asciiOnly and string.sub(msg, 1, 1) ~= "[" and not string.find(msg, "coeff=", 1, true) then
				local low = string.lower(msg)
				-- 正常购买/登机/搬运有视觉反馈，不占用通知栏；只提示失败/被拦截
				local normal = string.sub(low, 1, 7) == "bought " or string.sub(low, 1, 8) == "boarded "
					or string.sub(low, 1, 14) == "moving rocket " or string.sub(low, 1, 16) == "rebirth complete"
				if not normal then
					local color = Color3.fromRGB(255, 230, 120)
					if string.find(low, "insufficient", 1, true) or string.find(low, "need ", 1, true) or string.find(low, "requires", 1, true)
						or string.find(low, "cannot", 1, true) or string.find(low, "already", 1, true) or string.find(low, "max", 1, true)
						or string.find(low, "invalid", 1, true) or string.find(low, "rejected", 1, true) or string.find(low, "lost", 1, true) then
						color = Color3.fromRGB(255, 90, 90)
					end
					notify(msg, 3, color)
				end
			end
		end
	end
end)

-- ---------- 启动：向服务端要初始数据（每 5 秒重试，最多 3 次，收到任意广播即停；防事件先于监听/服务端漏回） ----------
task.spawn(function()
	for attempt = 1, 3 do
		BuyEvent:FireServer("init")
		task.wait(5)
		if receivedAny then break end
		uwarn(string.format("[RocketIncremental] Waiting for server init timed out, retrying (%d/3)", attempt))
	end
end)

-- ---------- 按压反馈兜底：飞行 HUD 可点节点（LeftButton/RightButton/StopEngine 若存在于 UI）
-- 其按住移动 / 停机逻辑在其它模块（Client_Flight），此处仅叠加视觉按压反馈，不抢事件 ----------
for _, fbName in ipairs({"LeftButton", "RightButton", "StopEngine", "Left", "Right", "Stop"}) do
	local fb = find(flying, fbName, "TextButton") or find(flying, fbName, "ImageButton")
	if fb then installPressFeedback(fb) end
end

-- ---------- 按压反馈全量兜底：递归扫描 UI 根下所有 TextButton/ImageButton，
-- 凡未挂 PressFeedback 标记的一律补上缩放（含 Studio 新增/漏挂的按钮，防重复挂载） ----------
local function scanInstallPressFeedback(container)
	if not container then return end
	for _, c in ipairs(container:GetChildren()) do
		if (c:IsA("TextButton") or c:IsA("ImageButton")) and not c:FindFirstChild("PressFeedback") then
			installPressFeedback(c)
		end
		scanInstallPressFeedback(c)
	end
end
scanInstallPressFeedback(root)

return M
