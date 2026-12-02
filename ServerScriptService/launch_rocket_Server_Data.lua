-- ============================================================
-- launch_rocket_Server_Data.lua  （Script）  [拆分自 launch_rocket_Core.lua]
-- 功能模块：数据与商店
--   玩家档案 / 默认拥有 / 存档读写(DataStore) / 金币 / 等级 / 经验 / 升级 /
--   购买火箭燃料 / 装备 / pushInit / 价格函数
-- 放置：ServerScriptService（与 Config.lua 同目录）
-- 职责：创建全部 RemoteEvents，并提供跨模块共享的全局符号
-- 装配：原 launch_rocket_Core.lua 入口脚本中 require 本模块（顺序最先）
-- 跨模块共享全局：profiles / saves / LaunchEvent / BuyEvent / MoveEvent /
--   StopEvent / DeboardEvent / NotifyEvent / RocketVisualEvent / getProfile /
--   checkLevelUp / pushInit / saveProfileToDataStore / loadProfileFromDataStore
-- ============================================================

-- ==================== 模块导出表（跨模块共享总线） ====================
-- 本模块为 ModuleScript 风格：require 后返回导出表 M。
-- 装配时由入口脚本按顺序 require：Config -> Server_Data -> Server_Scene -> Server_Flight。
-- Scene / Flight 通过 M 获取本模块符号，并把各自导出符号注册到 M（M 即跨模块总线）。
local M = {}

local Config = require(script.Parent.launch_rocket_Config)
local Analytics = require(script.Parent.launch_rocket_Server_Analytics)

-- 服务端通知里的金币：普通单位，保留2位小数
local function moneyStr(v)
	v = tonumber(v) or 0
	local av = math.abs(v)
	local suffix, scaled = "", av
	if av >= 1e9 then suffix, scaled = "B", av / 1e9
	elseif av >= 1e6 then suffix, scaled = "M", av / 1e6
	elseif av >= 1e3 then suffix, scaled = "K", av / 1e3 end
	return (v < 0 and "-" or "") .. string.format("%.2f", scaled) .. suffix
end

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

-- ==================== RemoteEvents（全局：供 Scene / Flight 模块共享） ====================
local function newRemote(name)
	local old = ReplicatedStorage:FindFirstChild(name)
	if old then
		old:Destroy()   -- 清理同名残留，防客户端 WaitForChild 绑定到无人监听的旧实例
	end
	local ev = Instance.new("RemoteEvent")
	ev.Name = name
	ev.Parent = ReplicatedStorage
	return ev
end
LaunchEvent = newRemote("LaunchEvent")    -- FireServer(launchCoeff) 点火
BuyEvent    = newRemote("BuyEvent")       -- FireServer("fuel"/"rocket", id) / ("rebirth")
MoveEvent   = newRemote("MoveEvent")      -- FireServer(dir) 飞行左右
StopEvent   = newRemote("StopEvent")      -- FireServer() 停发动机
DeboardEvent = newRemote("DeboardEvent")  -- FireServer() 取消登机/离机（恢复角色与火箭状态）
NotifyEvent = newRemote("NotifyEvent")    -- 服务端 -> 客户端 UI 广播
RocketVisualEvent = newRemote("RocketVisualEvent")  -- v21：服务端 -> 所有客户端，火箭本地摆位生命周期通知（start/end/theta_stop）——不再克隆替身，仅通知客户端开始/结束对真实火箭的本地平滑摆位
AutoBoardEvent = newRemote("AutoBoardEvent")  -- AUTO 自动登机请求（客户端 -> 服务端，参数=火箭实例；复用 onBoarding 全部校验）
HitEvent = newRemote("HitEvent")  -- 2026-11-29：客户端视觉碰撞检测上报（客户端权威位置 → 服务端只做冷却/效果）
M.LaunchEvent = LaunchEvent
M.BuyEvent = BuyEvent
M.MoveEvent = MoveEvent
M.StopEvent = StopEvent
M.DeboardEvent = DeboardEvent
M.NotifyEvent = NotifyEvent
M.RocketVisualEvent = RocketVisualEvent
M.AutoBoardEvent = AutoBoardEvent
M.HitEvent = HitEvent

-- ==================== DataStore 持久化（RocketIncrementalData） ====================
-- 测试环境需在 Studio 打开 DataStore 开关；未启用时 dataStore=nil，自动回退内存存档
local DataStoreService = game:GetService("DataStoreService")
local DATASTORE_KEY = "Player_"   -- key = DATASTORE_KEY .. player.UserId
local dataStore
pcall(function()
	dataStore = DataStoreService:GetDataStore("RocketIncrementalData")
end)
if not dataStore then
	warn("[RocketIncremental] DataStore 未启用（Studio 需开启 DataStore 开关），回退内存存档")
end

-- ==================== 玩家数据（demo 内存存档） ====================
profiles = {}   -- 全局：Scene（死亡处理/玩家进出）/ Flight（推进查询）共享
-- 永久存档（内存级；demo 无 DataStore，玩家离开时保存、重进恢复，不删进度）
saves = {}      -- 全局：Scene 的 PlayerRemoving 会写入 saves[player.UserId]

-- v5：初始默认拥有列表 = Config.launchSite.worldRocketIds（当前 { 1 } → 仅拥有型号 1）。
-- 第一世界新玩家/无存档兜底由此生成；有存档则按存档真实 ownedRockets 恢复（数量/型号动态）。
-- v67：总档数（型号 1..maxRocketId、燃料 1..maxFuelId）
local function maxRocketId()
	return #Config.rocketThrust + (#Config.rocketThrust11_13 or 0)
end
local function maxFuelId()
	return #Config.fuelTime + (#Config.fuelTime8_10 or 0)
end
local function defaultOwnedRockets()
	-- v67 测试开关：解锁「每个世界赠送的火箭」（世界 i → 型号 i），
	-- 不是 1..maxRocketId 的推力等级（那些是第一个世界内的升级档位，不是火箭种类）
	if Config.test and Config.test.unlockAllRockets then
		local set = {}
		local n = math.min(Config.test.unlockWorldCount or 4, 4)   -- 目前只有 4 套模型
		for id = 1, n do set[id] = true end
		return set
	end
	local worldIds = Config.launchSite.worldRocketIds or { 1 }
	if #worldIds == 0 then worldIds = { 1 } end
	local set = {}
	for _, id in ipairs(worldIds) do set[id] = true end
	return set
end
local function defaultOwnedFuels()
	-- v67 测试开关：Config.test.unlockAllFuels = true 时全开（所有燃料档）
	if Config.test and Config.test.unlockAllFuels then
		local set = {}
		for id = 1, maxFuelId() do set[id] = true end
		return set
	end
	return { [1] = true }
end

-- getProfile：全局（Scene 的登机/场景分配、Flight 的起飞/结算均调用）
-- 注意：不能写 local function（会隐藏全局名，导致后加载模块解析到 nil）
getProfile = function(player)
	local p = profiles[player]
	if not p then
		-- v9 清档开关：resetAllData=true 时忽略内存旧档，强制默认档案（防服内旧档退出时又写回）。
		-- 仅当 profiles 中尚无该玩家（首次创建）时进入，profiles 缓存后不再触发，天然"仅进服加载瞬间生效"；
		-- DataStore 默认档由 loadProfileFromDataStore 的 v9 分支写回（per-player 只写一次）。
		if Config.test and Config.test.resetAllData then
			p = nil
		else
			p = saves[player.UserId]   -- 重进恢复内存存档（不丢进度）
		end
		if p then
			-- 恢复时清理旧实例引用与大厅临时状态（永久数据保留）
			p.flying = nil
			p.boardedRocket = nil
			p.hallRockets = {}
			p.launchPad = nil
			p.launchRockets = {}
		else
			p = {
				money = 0,
				level = 1,
				exp = 0,
				rocketId = 1,       -- 当前装备火箭（发射台那枚的推力档）
				fuelId = 1,         -- 当前装备燃料（发射台那枚的燃料档）
				rocketUpgrades = {}, -- v74：按火箭型号分别保存推力/燃料档（升级跟随发射台上的火箭）
				ownedRockets = defaultOwnedRockets(),
				ownedFuels = defaultOwnedFuels(),
				bestHeight = 0,     -- 历史最高高度（显示 km）
				bestLine = 0,       -- 历史最高纪录（内部单位）
				flying = nil,       -- 飞行状态
				rebirths = 0,
				-- v7.7：累计统计（信息牌展示用，跨重生不清零）
				totalFlights = 0,   -- 累计发射次数（每次结算 +1）
				totalHeight = 0,    -- 累计飞行高度（km，每次结算累加）
				totalCoins = 0,     -- 累计赚取金币（每次结算累加）
				-- v7.8：存档类累计数据扩展（信息牌展示用，跨重生不清零）
				playtime = 0,       -- 累计在线游玩时长（秒，离开/保存时累加，跨会话累计）
				totalFuelUsed = 0,  -- 累计燃料消耗（吨，每次结算按飞行秒数×消耗率累加）
			}
		end
		-- v6.27 调试：debugMoney=true 时进服自动补满金币到 99999（新档/内存恢复档路径；
		--       DataStore 老档在 loadProfileFromDataStore 合并后同样处理，避免合并覆盖本处已补值）
		if Config.test and Config.test.debugMoney then
			p.money = math.max(p.money or 0, 99999)
		end
		-- v67 测试开关：无论新建档还是恢复内存/DataStore 存档，都把拥有列表补满
		--（恢复路径会带回旧档的 ownedRockets，只靠默认值不够）
		if Config.test and Config.test.unlockAllRockets then
			p.ownedRockets = p.ownedRockets or {}
			local nW = math.min(Config.test.unlockWorldCount or 4, 4)
			for id = 1, nW do p.ownedRockets[id] = true end
		end
		if Config.test and Config.test.unlockAllFuels then
			p.ownedFuels = p.ownedFuels or {}
			for id = 1, maxFuelId() do p.ownedFuels[id] = true end
		end
		profiles[player] = p
		-- v7.8：进服时刻记录（保存时累计 playtime；仅内存字段，不入 DataStore）
		p.joinTime = os.clock()
	end
	return p
end

-- ==================== 升级 ====================
-- 全局：Flight 的实时到账/结算调用
checkLevelUp = function(profile)
	local leveled = false
	while profile.level < Config.maxLevel and profile.exp >= Config.levelExp[profile.level + 1] do
		profile.level += 1
		leveled = true
	end
	return leveled
end

-- ==================== 价格函数 ====================
-- v3：按型号取价格（主表优先，超出主表读扩展表；扩展表缺失/为 nil 视为不可买）
local function priceAt(list, ext, id)
	if id and list[id] ~= nil then return list[id] end
	if id and ext then return ext[id - #list] end
end
-- v3：下一型号价格（商店按钮直接买下一型号时校验用）
local function nextPriceFor(list, ext, id)
	return priceAt(list, ext, id + 1)
end
-- v6.31：燃料时间/推力数值取值（主表优先，扩展表兜底；越界 nil，由调用方兜底初始值）
local function fuelTimeAt(id)
	if id and Config.fuelTime[id] ~= nil then return Config.fuelTime[id] end
	if id and Config.fuelTime8_10 then return Config.fuelTime8_10[id - 7] end
end
local function thrustAt(id)
	if id and Config.rocketExtraThrust and Config.rocketExtraThrust[id] ~= nil then return Config.rocketExtraThrust[id] end
	if id and Config.rocketThrust[id] ~= nil then return Config.rocketThrust[id] end
	if id and Config.rocketThrust11_13 then return Config.rocketThrust11_13[id - 10] end
end
-- 2026-11-29：老火箭额外分支——型号的档位顺序与下一档/价格
local function typeTiersOf(typeId)
	return Config.typeTiers and Config.typeTiers[typeId]
end
local function typeOfTier(id)
	if Config.typeTiers then
		for t, list in pairs(Config.typeTiers) do
			for _, v in ipairs(list) do
				if v == id then return t end
			end
		end
	end
	if id and id >= 6 and id <= 10 then return 2 end
	return 1
end
local function nextTierOf(typeId, cur)
	local list = typeTiersOf(typeId)
	if not list then return nil end
	for i = 1, #list do
		if list[i] == cur then return list[i + 1] end
	end
	return nil
end
local function rocketPriceAt(id)
	if id and Config.rocketExtraPrice and Config.rocketExtraPrice[id] ~= nil then return Config.rocketExtraPrice[id] end
	return priceAt(Config.rocketPrice, Config.rocketPrice11_13, id)
end
-- v7.6.1：合并主表与扩展表为连续价格表（燃料 1-7 + 8-10、火箭 1-10 + 11-13），供客户端上限判断与价格展示
local function mergePriceTable(list, ext)
	local merged = {}
	if list then
		for i, v in ipairs(list) do merged[i] = v end
	end
	if ext then
		for i, v in ipairs(ext) do merged[#list + i] = v end
	end
	return merged
end

-- v3 修复：客户端初始数据无条件推送（BuyEvent init / PlayerAdded / 在线补发 / 存档合并后均复用，保证事件绑定顺序不影响）
-- 全局：Scene 的 PlayerAdded / 在线补发调用
pushInit = function(player, profile)
	-- 2026-11-29：按当前型号的档位顺序取“下一档”（老火箭额外分支 14/15，新火箭 6-10）
	local curType = typeOfTier(profile.rocketId)
	local nextRocketTier = nextTierOf(curType, profile.rocketId)
	NotifyEvent:FireClient(player, {
		type = "init",
		money = profile.money,
		level = profile.level,
		exp = profile.exp,
		levelNeed = Config.levelExp[math.min(profile.level + 1, Config.maxLevel)],
		bestHeight = profile.bestHeight,
		rocketId = profile.rocketId,
		fuelId = profile.fuelId,
		ownedRockets = profile.ownedRockets,
		ownedFuels = profile.ownedFuels,
		rocketTypePrice = Config.rocketTypePrice,
		rocketTypeName = Config.rocketTypeName,
			-- v75：当前世界的天空盒分段（客户端 Skybox 据此替换内置表）
			skyboxStages = (function()
				local W = Config.worlds and Config.worlds[Config.currentWorld or 1]
				return W and W.skybox and W.skybox.stages or nil
			end)(),
		launchMin = Config.launchCoeffMin,
		launchMax = Config.launchCoeffMax,
		-- 2026-11-30：障碍改客户端本地每局生成，进服即下发地形配置
		terrainGen = Config.terrainGen,
		terrainScale = (Config.scaleStudsPerKm or 50),
		-- v7.x：发射倒计时与蓄力节奏（客户端 init 读取后覆盖 CHARGE_SECONDS/CHARGE_TICKS）
		launchCountdownSeconds = Config.launchCountdownSeconds,
		launchChargeTicks = Config.launchChargeTicks,
		-- v3：下一型号价格（TitleLabel 展示；已满级时字段为 nil，客户端显示"已满级"）
		nextFuelId = profile.fuelId + 1,
		nextRocketId = nextRocketTier,
		nextFuelPrice = (profile.fuelId < #Config.fuelTime) and nextPriceFor(Config.fuelPrice, Config.fuelPrice8_10, profile.fuelId) or nil,
		nextRocketPrice = nextRocketTier and rocketPriceAt(nextRocketTier) or nil,
		-- 2026-11-29：推荐优先新火箭（SLS）——客户端在 STS 分支档(14/15)时改推 SLS 型号/下一档
		ownSls = (profile.ownedRockets and profile.ownedRockets[2]) or false,
		slsTypePrice = Config.rocketTypePrice and Config.rocketTypePrice[2] or nil,
		slsBaseThrust = Config.rocketThrust and Config.rocketThrust[6] or nil,   -- 新火箭 SLS1 推力（购买前对比展示）
		nextSlsId = (function()
			if not (profile.ownedRockets and profile.ownedRockets[2]) then return nil end
			local up = profile.rocketUpgrades and profile.rocketUpgrades[2]
			return nextTierOf(2, (up and up.thrust) or 6)
		end)(),
		nextSlsPrice = (function()
			if not (profile.ownedRockets and profile.ownedRockets[2]) then return nil end
			local up = profile.rocketUpgrades and profile.rocketUpgrades[2]
			local nid = nextTierOf(2, (up and up.thrust) or 6)
			return nid and rocketPriceAt(nid) or nil
		end)(),
		-- v6.30：商店重构（Fuel/Trust 商品项选择器）需要完整燃料价格表与最大型号（demo 世界 1-7）
		-- v7.6：上限计入扩展表（燃料共 10 档、火箭共 13 档），价格表合并扩展档，供客户端上限判断与价格展示
		maxFuel = #Config.fuelTime,
		maxRocket = #Config.rocketThrust,
		fuelPrices = mergePriceTable(Config.fuelPrice, Config.fuelPrice8_10),
		rocketPrices = mergePriceTable(Config.rocketPrice, Config.rocketPrice11_13),
		-- v6.31：商店 Change Before/After 前后值（燃料秒数 / 推力牛数，当前型号→下一型号；nil 表示已满级不可再升级）
		fuelTimeCur = fuelTimeAt(profile.fuelId),
		fuelTimeNext = (profile.fuelId < #Config.fuelTime) and fuelTimeAt(profile.fuelId + 1) or nil,
		fuelBurnRateKgPerSec = Config.fuelBurnRateKgPerSec,
		thrustCur = thrustAt(profile.rocketId),
		thrustNext = nextRocketTier and thrustAt(nextRocketTier) or nil,
		-- 重生：当前重生次数 / 下一阶段需求等级 / 当前与下一阶段经验、收益倍率（面板 Process/Change 显示）
		rebirths = profile.rebirths or 0,
		rebirthNextLevel = Config.rebirth and Config.rebirth.requireLevel[(profile.rebirths or 0) + 1],
		rebirthExpMult = Config.rebirth and Config.rebirth.expMult[math.min((profile.rebirths or 0) + 1, #Config.rebirth.expMult)],
		rebirthCoinMult = Config.rebirth and Config.rebirth.coinMult[math.min((profile.rebirths or 0) + 1, #Config.rebirth.coinMult)],
		rebirthNextExpMult = Config.rebirth and Config.rebirth.expMult[(profile.rebirths or 0) + 2],
		rebirthNextCoinMult = Config.rebirth and Config.rebirth.coinMult[(profile.rebirths or 0) + 2],
		-- v6.31：重生后下一阶段倍率（After 显示；越界 nil 表示已达最大阶段，客户端显示 MAX）
		rebirthNextExpMult = Config.rebirth and Config.rebirth.expMult[(profile.rebirths or 0) + 2],
		rebirthNextCoinMult = Config.rebirth and Config.rebirth.coinMult[(profile.rebirths or 0) + 2],
		rebirthMax = Config.rebirth and Config.rebirth.maxRebirths or 0,
	})
end

-- ==================== 购买 / 装备事件 ====================
-- v74：升级数据跟随“发射台上的那个火箭”——每个火箭型号（world rocket type）分别保存推力/燃料档位。
-- 买升级 = 升级发射台上那枚火箭；切换发射台火箭时，profile.rocketId/fuelId 同步成该型号的档位。
local function findPadRocketOf(player, profile)
	local states = M.rocketStates or {}
	for rk, st in pairs(states) do
		if st and not st.background and st.onPad and rk and rk.Parent
			and (st.owner == player.UserId or (profile.launchPad and st.padIdx == profile.launchPad)) then
			return rk, st
		end
	end
	return nil
end
local function typeBaseThrust(typeId)
	local list = Config.typeTiers and Config.typeTiers[typeId]
	if list and list[1] then return list[1] end
	return 1
end
local function upgradesFor(profile, typeId)
	profile.rocketUpgrades = profile.rocketUpgrades or {}
	local up = profile.rocketUpgrades[typeId]
	local base = typeBaseThrust(typeId)
	if not up then
		-- 2026-11-29：新买/首次使用的型号从它自己的 1 级起步（SLS → 档 6，而不是全局档 1）；
		-- 燃料不重置：沿用玩家当前燃料档
		up = { thrust = base, fuel = profile.fuelId or 1 }
		profile.rocketUpgrades[typeId] = up
	elseif base > 1 and (up.thrust or 1) <= 1 and (up.fuel or 1) <= 1 then
		-- 修复旧存档里被错误初始化为全局档 1 / 燃料档 1 的新型号记录
		up.thrust = base
		up.fuel = profile.fuelId or 1
	end
	return up
end
local function syncActiveUpgrades(profile, typeId)
	local up = upgradesFor(profile, typeId)
	profile.rocketId = up.thrust
	profile.fuelId = up.fuel
	return up
end
M.syncActiveUpgrades = syncActiveUpgrades

-- 购买火箭种类（BuyEvent buytype / 机库 ProximityPrompt 共用）
local function buyRocketType(player, typeId)
	local profile = getProfile(player)
	typeId = tonumber(typeId)
	local price = Config.rocketTypePrice and Config.rocketTypePrice[typeId]
	local typeName = (Config.rocketTypeName and Config.rocketTypeName[typeId]) or tostring(typeId)
	if not typeId or not price or price <= 0 then
		NotifyEvent:FireClient(player, { type = "log", msg = "This rocket type cannot be bought." })
		return
	end
	if profile.ownedRockets and profile.ownedRockets[typeId] then
		NotifyEvent:FireClient(player, { type = "log", msg = "You already own " .. typeName .. "." })
		return
	end
	if profile.money < price then
		NotifyEvent:FireClient(player, { type = "log", msg = string.format("Need $%s for %s.", moneyStr(price), typeName) })
		return
	end
	profile.money -= price
	profile.ownedRockets = profile.ownedRockets or {}
	profile.ownedRockets[typeId] = true
	Analytics.logCoinsSpent(player, price, profile.money, "Model-" .. tostring(typeName))
	-- 买过之后把这个型号背景机库的购买提示直接移除，避免还显示交互按钮
	for _, m in ipairs(workspace:GetDescendants()) do
		if m:IsA("Model") and m:GetAttribute("RocketBackground") == true and tonumber(m:GetAttribute("RocketId")) == typeId then
			for _, d in ipairs(m:GetDescendants()) do
				if d:IsA("ProximityPrompt") and d.Name == "BuyRocketPrompt" then d:Destroy() end
			end
		end
	end
	NotifyEvent:FireClient(player, { type = "money", money = profile.money })
	NotifyEvent:FireClient(player, { type = "log", msg = string.format("Bought %s for $%s.", typeName, moneyStr(price)) })
	pushInit(player, profile)
	pcall(function() saveProfileToDataStore(player, profile) end)
	local okScene, Scene = pcall(function()
		return require(script.Parent:WaitForChild("launch_rocket_Server_Scene"))
	end)
	if okScene and Scene.refreshHallRockets then
		pcall(Scene.refreshHallRockets, player)
	elseif M.refreshHallRockets then
		M.refreshHallRockets(player)
	end
	-- 2026-12-01：买新火箭后自动走“机库⇄发射台”搬运流程（新火箭先进机库，再自动搬上台，台上旧型号回机库）
	if okScene and Scene and Scene.startLaunchMove then
		task.delay(0.8, function()
			pcall(function()
				local padIdx = profile.launchPad
				if not padIdx then return end
				local best, bestId = nil, -1
				for _, m in ipairs(workspace:GetDescendants()) do
					if m:IsA("Model")
						and m:GetAttribute("OwnerUserId") == player.UserId
						and m:GetAttribute("RocketBackground") ~= true
						and m:GetAttribute("RocketSlot") ~= nil
						and tonumber(m:GetAttribute("RocketId")) == tonumber(typeId) then
						local id = tonumber(m:GetAttribute("RocketId")) or 0
						if id > bestId then best, bestId = m, id end
					end
				end
				if best then
					local okMove, reason = Scene.startLaunchMove(player, padIdx, best)
					if not okMove then
						warn("[RocketDiag] buy auto move: " .. tostring(reason))
					end
				end
			end)
		end)
	end
end
M.buyRocketType = buyRocketType

BuyEvent.OnServerEvent:Connect(function(player, kind, id)
	local ok, err = pcall(function()
		local profile = getProfile(player)
		kind = tostring(kind)
		local idNum = tonumber(id)
		if kind == "init" then
			pushInit(player, profile)
			return
		end
		if kind == "fuel" then
			-- v74：升级的是发射台上的那枚火箭；没有火箭时英文提醒
			local padRocket, padSt = findPadRocketOf(player, profile)
			local typeId
			if padRocket then
				typeId = (padSt and padSt.rocketId) or padRocket:GetAttribute("RocketId") or typeOfTier(profile.rocketId) or 1
			else
				-- 2026-12-01：商店允许直接升级当前型号，不强制先把火箭搬上台
				typeId = typeOfTier(profile.rocketId) or 1
			end
			local up = syncActiveUpgrades(profile, typeId)
			local nextId = (idNum and idNum > 0) and idNum or (up.fuel + 1)
			local price = priceAt(Config.fuelPrice, Config.fuelPrice8_10, nextId)
			if price and profile.money >= price then
				profile.money -= price
				up.fuel = nextId
				profile.ownedFuels[nextId] = true
				syncActiveUpgrades(profile, typeId)
				Analytics.logCoinsSpent(player, price, profile.money, "Fuel-F" .. tostring(nextId))
				NotifyEvent:FireClient(player, { type = "money", money = profile.money })
				-- 燃料升级改变视觉尺寸，必须刷新场景重建发射台/机库
				pcall(function() if M.rescalePadRocket then M.rescalePadRocket(player, profile) end end)
				if M.refreshHallRockets then M.refreshHallRockets(player) end
			else
				NotifyEvent:FireClient(player, { type = "log", msg = price and "Fuel: insufficient coins" or "Fuel already at max tier" })
			end
			pushInit(player, profile)
		elseif kind == "rocket" then
			-- v74：升级的是发射台上的那枚火箭；不再写 ownedRockets（那是世界火箭种类，不是推力档）
			local padRocket, padSt = findPadRocketOf(player, profile)
			local typeId
			if padRocket then
				typeId = (padSt and padSt.rocketId) or padRocket:GetAttribute("RocketId") or typeOfTier(profile.rocketId) or 1
			else
				-- 2026-12-01：商店允许直接升级当前型号，不强制先把火箭搬上台
				typeId = typeOfTier(profile.rocketId) or 1
			end
			local up = syncActiveUpgrades(profile, typeId)
			-- 2026-11-29：按型号自己的档位顺序取下一档（老火箭额外分支 14/15，新火箭 6-10）
			local nextId = (idNum and idNum > 0) and idNum or nextTierOf(typeId, up.thrust)
			local price = nextId and rocketPriceAt(nextId) or nil
			if price and profile.money >= price then
				profile.money -= price
				up.thrust = nextId
				syncActiveUpgrades(profile, typeId)
				Analytics.logCoinsSpent(player, price, profile.money, "Rocket-T" .. tostring(nextId))
				NotifyEvent:FireClient(player, { type = "money", money = profile.money })
				pcall(function() if M.rescalePadRocket then M.rescalePadRocket(player, profile) end end)
				if M.refreshHallRockets then M.refreshHallRockets(player) end
			else
				NotifyEvent:FireClient(player, { type = "log", msg = price and "Rocket: insufficient coins" or "Rocket already at max tier" })
			end
			pushInit(player, profile)
		elseif kind == "buytype" then
			buyRocketType(player, idNum)
		elseif kind == "equipFuel" then
			if profile.ownedFuels[idNum] then profile.fuelId = idNum end
		elseif kind == "equipRocket" then
			if profile.ownedRockets[idNum] then
				profile.rocketId = idNum
				-- v67：切换型号后立即重建机库/发射台——否则场景里的火箭还是旧模型，
				-- 测试时要重新进服才看得到新型号（与 fuel 分支同理）
				if M.refreshHallRockets then M.refreshHallRockets(player) end
			end
		elseif kind == "rebirth" then
			-- 重生结算：等级达到下一阶段需求 → 重生次数 +1，等级/经验重置，倍率提升（数值以游戏数据 6cPlGU 为准）
			local rb = Config.rebirth
			if not (rb and rb.requireLevel) then
				NotifyEvent:FireClient(player, { type = "log", msg = "Rebirth: rebirth config missing" })
				return
			end
			local nextStage = (profile.rebirths or 0) + 1
			local needLevel = rb.requireLevel[nextStage]
			if not needLevel then
				NotifyEvent:FireClient(player, { type = "log", msg = "Rebirth: max rebirth stage reached" })
				return
			end
			if profile.level < needLevel then
				NotifyEvent:FireClient(player, { type = "log", msg = string.format("Rebirth: requires level %d (currently %d)", needLevel, profile.level) })
				return
			end
			-- 结算：重生次数 +1、等级/经验重置（货币与火箭/燃料拥有保留）
			profile.rebirths = nextStage
			profile.level = 1
			profile.exp = 0
			profile.money = 0
			Analytics.logRebirth(player, profile.rebirths)
			NotifyEvent:FireClient(player, {
				type = "rebirthed",
				rebirths = profile.rebirths,
				level = profile.level,
				exp = profile.exp,
				levelNeed = Config.levelExp[math.min(profile.level + 1, Config.maxLevel)],
				expMult = rb.expMult[math.min(nextStage + 1, #rb.expMult)],
				coinMult = rb.coinMult[math.min(nextStage + 1, #rb.coinMult)],
				-- v6.31.1：补齐下一阶段倍率与上限，客户端 rebirthed 分支可直接刷新 After（与 pushInit 的 rebirths+2 公式一致），
				-- 避免重生瞬间 rebirthNextExpMult 为 nil 导致 After 显示 MAX / 无变化
				rebirthNextExpMult = rb.expMult[nextStage + 2],
				rebirthNextCoinMult = rb.coinMult[nextStage + 2],
				rebirthMax = rb.maxRebirths or 0,
				rebirthNextLevel = rb.requireLevel[nextStage + 1],
			})
			pushInit(player, profile)
			if M.refreshHallRockets then M.refreshHallRockets(player) end
		end
	end)
	if not ok then
		warn("[RocketIncremental] [Server] 事件处理异常: " .. tostring(err))
		NotifyEvent:FireClient(player, { type = "log", msg = "[Server Error] " .. tostring(err) })
	end
end)

-- ==================== DataStore 存取（RocketIncrementalData，key="Player_"..UserId） ====================
-- 失败/未启用时回退内存存档；只读写默认结构白名单字段，避免引入第二套冲突字段；GetAsync/SetAsync 均 pcall 包裹
local DATASTORE_FIELDS = {
	money = true, level = true, exp = true,
	rocketId = true, fuelId = true,
	rocketUpgrades = true,   -- v74：按火箭型号保存的推力/燃料升级档
	ownedRockets = true, ownedFuels = true,
	bestHeight = true, bestLine = true, rebirths = true,
	-- v7.7：累计统计持久化（老档缺失字段由 getProfile 默认值兜底，不覆盖存档字段）
	totalFlights = true, totalHeight = true, totalCoins = true,
	-- v7.8：游玩时长 / 累计燃料吨数持久化
	playtime = true, totalFuelUsed = true,
}

-- v4 优化：异步保存待确认表（UserId → profile）
-- 正常离开时走异步保存（不阻塞退出）；服务器关闭时对仍在待确认列表的玩家同步补存，
-- 既避免退出卡顿，又保证关闭瞬间不丢档
local pendingSaves = {}

-- v9：清档一次性守卫（per-player）——resetAllData 只在进服加载瞬间写一次 DataStore 默认档，
-- 脚本重载的"已在线玩家补发循环"再次调用时不再重复清档，运行中收益不被清零
local resetDone = {}

-- 全局：Scene 的 PlayerRemoving 调用
saveProfileToDataStore = function(player, profile)
	if not dataStore then return end
	-- v7.8：保存前把本次在线时长累计进 playtime（joinTime 为进服/上次保存时刻；累加后重置，防异步重复累计）
	profile.playtime = (profile.playtime or 0) + math.max(0, os.clock() - (profile.joinTime or os.clock()))
	profile.joinTime = os.clock()
	local payload = {}
	for k in pairs(DATASTORE_FIELDS) do
		payload[k] = profile[k]
	end
	local key = DATASTORE_KEY .. player.UserId
	pendingSaves[player.UserId] = profile
	task.spawn(function()
		local ok, err = pcall(function()
			dataStore:SetAsync(key, payload)
		end)
		pendingSaves[player.UserId] = nil
		if not ok then
			warn("[RocketIncremental] DataStore 保存失败（已保留内存存档兜底）: " .. tostring(err))
		end
	end)
end

-- 全局：Scene 的 PlayerAdded / 在线补发调用
loadProfileFromDataStore = function(player)
	if not dataStore then return end
	local key = DATASTORE_KEY .. player.UserId
	task.spawn(function()
		-- v8 清档开关：resetAllData=true 时忽略 DataStore 旧档，强制默认档案并写回
		-- （解决"删除 DataStore 后退出时又把内存旧档写回"的问题）
		-- v9 修复：清档仅在"进服加载瞬间"生效一次——不再在异步回调中重置运行中的内存 profile
		-- （原 v8 用 getProfile(player) 后逐字段清零：task.spawn 与玩家操作并发，脚本重载补发循环
		--  会对已在线玩家再次执行本分支，把运行中累计的 money 反复清 0，收益永远显示 0）。
		-- 内存默认档由 getProfile 的 v8 分支在首次创建时保证（profiles 缓存后天然不再触发），
		-- 此处仅负责把默认档写回 DataStore，且 per-player 只写一次。
		if Config.test and Config.test.resetAllData then
			if not resetDone[player.UserId] then
				resetDone[player.UserId] = true
				local payload = {
					money = 0, level = 1, exp = 0,
					rocketId = 1, fuelId = 1,
					ownedRockets = defaultOwnedRockets(),
					ownedFuels = defaultOwnedFuels(),
					bestHeight = 0, bestLine = 0, rebirths = 0,
					totalFlights = 0, totalHeight = 0, totalCoins = 0,
					playtime = 0, totalFuelUsed = 0,
				}
				local ok, err = pcall(function()
					dataStore:SetAsync(key, payload)
				end)
				if not ok then
					warn("[RocketIncremental] 清档写回 DataStore 失败（内存已强制默认）: " .. tostring(err))
				else
					warn("[清档] 已重置玩家 " .. player.Name .. " 的存档为默认")
				end
			end
			if M.refreshHallRockets then M.refreshHallRockets(player) end
			return
		end
		local ok, data = pcall(function()
			return dataStore:GetAsync(key)
		end)
		if not ok then
			warn("[RocketIncremental] DataStore 加载失败，回退默认/内存存档: " .. tostring(data))
			return
		end
		if type(data) ~= "table" then return end
		local profile = getProfile(player)
		-- 合并：仅接受默认结构已有字段（不引入第二套字段），存档值优先于默认值，不覆盖存档字段
		for k in pairs(DATASTORE_FIELDS) do
			if data[k] ~= nil then
				if k == "ownedRockets" or k == "ownedFuels" then
					-- 并集：进服到读档完成之间买的东西不能丢
					local merged = {}
					for id in pairs(data[k] or {}) do merged[id] = true end
					for id in pairs(profile[k] or {}) do merged[id] = true end
					profile[k] = merged
				elseif k == "money" or k == "exp" or k == "bestHeight"
					or k == "totalFlights" or k == "totalHeight" or k == "totalCoins" or k == "totalFuelUsed"
					or k == "rocketId" or k == "fuelId" then
					profile[k] = math.max(tonumber(profile[k]) or 0, tonumber(data[k]) or 0)
				else
					profile[k] = data[k]
				end
			end
		end
		-- 兜底初始化（存档为空表时保证基础进度可用；默认拥有列表由 Config.launchSite.worldRocketIds 生成）
		if not profile.ownedRockets or next(profile.ownedRockets) == nil then
			profile.ownedRockets = defaultOwnedRockets()
		end
		if not profile.ownedFuels or next(profile.ownedFuels) == nil then
			profile.ownedFuels = defaultOwnedFuels()
		end
		-- v6.27 调试：DataStore 老档合并后同样补满金币（与 getProfile 分支一致，防合并覆盖）
		if Config.test and Config.test.debugMoney then
			profile.money = math.max(profile.money or 0, 99999)
		end
		-- 合并完成后刷新大厅展示（等级/解锁型号）与客户端初始数据
		if M.refreshHallRockets then M.refreshHallRockets(player) end
		local curType = typeOfTier(profile.rocketId)
		local nextRocketTier = nextTierOf(curType, profile.rocketId)
		NotifyEvent:FireClient(player, {
			type = "init",
			money = profile.money,
			level = profile.level,
			exp = profile.exp,
			levelNeed = Config.levelExp[math.min(profile.level + 1, Config.maxLevel)],
			bestHeight = profile.bestHeight,
			rocketId = profile.rocketId,
			fuelId = profile.fuelId,
			ownedRockets = profile.ownedRockets,
			ownedFuels = profile.ownedFuels,
			rocketTypePrice = Config.rocketTypePrice,
			rocketTypeName = Config.rocketTypeName,
			-- v75：当前世界的天空盒分段（客户端 Skybox 据此替换内置表）
			skyboxStages = (function()
				local W = Config.worlds and Config.worlds[Config.currentWorld or 1]
				return W and W.skybox and W.skybox.stages or nil
			end)(),
			launchMin = Config.launchCoeffMin,
			launchMax = Config.launchCoeffMax,
			terrainGen = Config.terrainGen,
			terrainScale = (Config.scaleStudsPerKm or 50),
			-- v7.x：发射倒计时与蓄力节奏（与 pushInit 保持一致）
			launchCountdownSeconds = Config.launchCountdownSeconds,
			launchChargeTicks = Config.launchChargeTicks,
			-- v6.30：商店重构（Fuel/Trust 商品项选择器）需要完整燃料价格表与最大型号（demo 世界 1-7）
			-- v7.6：上限计入扩展表（燃料共 10 档、火箭共 13 档），价格表合并扩展档，与 pushInit 保持一致
			maxFuel = #Config.fuelTime,
			maxRocket = #Config.rocketThrust,
			fuelPrices = mergePriceTable(Config.fuelPrice, Config.fuelPrice8_10),
			rocketPrices = mergePriceTable(Config.rocketPrice, Config.rocketPrice11_13),
			-- v3：下一型号价格（TitleLabel 展示；已满级时字段为 nil，客户端显示上限）
			nextFuelId = profile.fuelId + 1,
			nextRocketId = nextRocketTier,
			nextFuelPrice = (profile.fuelId < #Config.fuelTime) and nextPriceFor(Config.fuelPrice, Config.fuelPrice8_10, profile.fuelId) or nil,
			nextRocketPrice = nextRocketTier and rocketPriceAt(nextRocketTier) or nil,
			-- v6.31：商店 Change Before/After 前后值（燃料秒数 / 推力牛数，当前型号→下一型号；nil 表示已满级不可再升级）
			fuelTimeCur = fuelTimeAt(profile.fuelId),
			fuelTimeNext = (profile.fuelId < #Config.fuelTime) and fuelTimeAt(profile.fuelId + 1) or nil,
			fuelBurnRateKgPerSec = Config.fuelBurnRateKgPerSec,
			thrustCur = thrustAt(profile.rocketId),
			thrustNext = nextRocketTier and thrustAt(nextRocketTier) or nil,
			-- 重生字段（与 pushInit 一致：当前次数 / 下一阶段需求等级 / 经验、收益倍率）
			rebirths = profile.rebirths or 0,
			rebirthNextLevel = Config.rebirth and Config.rebirth.requireLevel[(profile.rebirths or 0) + 1],
			rebirthExpMult = Config.rebirth and Config.rebirth.expMult[math.min((profile.rebirths or 0) + 1, #Config.rebirth.expMult)],
			rebirthCoinMult = Config.rebirth and Config.rebirth.coinMult[math.min((profile.rebirths or 0) + 1, #Config.rebirth.coinMult)],
			rebirthNextExpMult = Config.rebirth and Config.rebirth.expMult[(profile.rebirths or 0) + 2],
			rebirthNextCoinMult = Config.rebirth and Config.rebirth.coinMult[(profile.rebirths or 0) + 2],
			-- v6.31：重生后下一阶段倍率（After 显示；越界 nil 表示已达最大阶段，客户端显示 MAX）
			rebirthNextExpMult = Config.rebirth and Config.rebirth.expMult[(profile.rebirths or 0) + 2],
			rebirthNextCoinMult = Config.rebirth and Config.rebirth.coinMult[(profile.rebirths or 0) + 2],
			rebirthMax = Config.rebirth and Config.rebirth.maxRebirths or 0,
		})
	end)
end

-- v4 补充：服务器关闭兜底——对“异步保存尚未确认完成”的玩家同步补存
-- （不依赖 GetPlayers：关闭瞬间玩家可能已被移除；由 pendingSaves 表记录未落盘档案，
--   只补存未完成的，避免重复保存拖慢关闭；同步 SetAsync 确保关闭前写盘）
game:BindToClose(function()
	for userId, profile in pairs(pendingSaves) do
		local payload = {}
		for k in pairs(DATASTORE_FIELDS) do
			payload[k] = profile[k]
		end
		local key = DATASTORE_KEY .. userId
		local ok, err = pcall(function()
			dataStore:SetAsync(key, payload)
		end)
		if not ok then
			warn("[RocketIncremental] DataStore 关闭兜底保存失败: " .. tostring(err))
		end
	end
end)


-- ==================== 导出（Scene/Flight 通过 require 本模块获取） ====================
M.profiles = profiles
M.saves = saves
M.getProfile = getProfile
M.checkLevelUp = checkLevelUp
M.pushInit = pushInit
M.saveProfileToDataStore = saveProfileToDataStore
M.loadProfileFromDataStore = loadProfileFromDataStore
-- v7.8：推力/燃料数值取值函数导出（信息牌"表现推力/表现燃料"展示用，与 pushInit 同源）
M.thrustAt = thrustAt
M.fuelTimeAt = fuelTimeAt
-- 运行期由 Scene 注册：M.refreshHallRockets
-- 运行期由 Scene 注册：M.rocketStates / M.rocketOwners / M.launchPads /
--   M.launchSiteEnabled / M.respawnPos / M.startLaunchMove / M.launchPadTopCenter /
--   M.setRocketPromptEnabled / M.setRocketState / M.resetRocketToHome / M.findSeat / M.setSeatInteractable /
--   M.hideCharacter / M.restoreCharacter / M.teleportPlayerToDefault / M.onBoarding / M.ensurePrompt /
--   M.findChildCI / M.templateForRocketId / M.ensureRocketPrimary / M.placeRocketOnTop /
--   M.visualScaleForProfile / M.scaleRocketVisual / M.sortedOwnedRocketIds /
--   M.spawnHallRocketsFor / M.removeHallRocketsFor / M.ensureLaunchPadForPlayer /
--   M.ensureLaunchSiteSpawn / M.removeLaunchPadsFor / M.handlePlayerDeath / M.ensureDeathHandler
-- 运行期由 Flight 注册：M.disengageRocketPhysics / M.engageRocketPhysics

return M
